-- Container contents stay the same on both screens: taking, putting in, and the first open.

local log = require("mirror.log")
local util = require("mirror.util")
local events = require("mirror.events")
local fs = require("mirror.fs")

local loot = {}

local MAIN = {
    "/Game/Inventory/Containers/BP_LootContainer.BP_LootContainer_C",
    "/Game/Inventory/Containers/ToolRequiredContainer/BP_MASTER_ToolRequiredContainer.BP_MASTER_ToolRequiredContainer_C",
    "/Game/Inventory/Containers/PicklockContainer/BP_MASTER_PicklockContainer.BP_MASTER_PicklockContainer_C",
    "/Game/Inventory/Containers/Containers/Airdrop/Master_AirdropContainer.Master_AirdropContainer_C",
    "/Game/Blueprints/BuildingSystem/Actors/Buildable_MASTER.Buildable_MASTER_C",
    "/Game/Blueprints/BuildingSystem/Actors/Containers/BuildableMaster_Container.BuildableMaster_Container_C",
    "/Game/Blueprints/BuildingSystem/Actors/Display/BuildableMaster_Display.BuildableMaster_Display_C",
    "/Game/Blueprints/BuildingSystem/Actors/Tents/BuildableMaster_Tent.BuildableMaster_Tent_C",
    "/Game/Blueprints/BuildingSystem/Actors/Benches/Buildable_BatteryCharger.Buildable_BatteryCharger_C",
    "/Game/Blueprints/Other/BP_CookingStation.BP_CookingStation_C",
    "/Game/Blueprints/Other/BP_CraftingStation.BP_CraftingStation_C",
    "/Game/Blueprints/Vehicles/BP_VehicleMaster.BP_VehicleMaster_C",
}
local F = require("mirror.fields")
local ITEMS, ITEM_ID, DURABILITY, INFO, COUNT, UID = F.ITEMS, F.ITEM_ID, F.DURABILITY, F.INFO, F.COUNT, F.UID

local cfg, role, session
-- Taken/put-in events must not expire: replaying a full contents list over a lost one dupes or loses items.
local channel = events.reliable("loot")
channel.past_cut = function(p) return p:sub(1, 2) == "L " end   -- a give-back: my bag, in no join save
-- Host -> guest full contents ("C <id> <ack> <items>"), kept apart so the event blob stays small.
local cchan = events.reliable("lootc", 64)
local applying = false
local hook_in = 0.0
local stats = { sent = 0, applied = 0, missing = 0, put = 0, added = 0 }
-- The same item has a different id in each game: alias maps theirs to ours, rev ours to theirs.
local alias = {}
local rev = {}
local paired_in = {}   -- my uid -> the container it was paired in
local added_once = {}
-- uid -> item asset of what this game last saw in a shared container: a take carries it, so the other game
-- can still find the item when the uid pairing isn't there yet (a fast take right after opening, before
-- the host's list was taken over, was acked but never removed - the next list brought the item back)
local da_of = {}
local put_sent = {}
local put_into = {}   -- uid -> the container its last put-in went to (put_sent's repeat check is per container)
local add_q, moved, move_q = {}, {}, {}
local JIG_COMP = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C"
local GENERATE = JIG_COMP .. ":InitializeJigComponent"
local REQUEST = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C:SERVER_RequestData"
local diag_left = 20
local PREFETCH = {
    "/Game/Inventory/Containers/BP_LootContainer.BP_LootContainer_C",
    "/Game/Inventory/Containers/ToolRequiredContainer/BP_MASTER_ToolRequiredContainer.BP_MASTER_ToolRequiredContainer_C",
    "/Game/Inventory/Containers/PicklockContainer/BP_MASTER_PicklockContainer.BP_MASTER_PicklockContainer_C",
    "/Game/Inventory/Containers/Containers/Airdrop/Master_AirdropContainer.Master_AirdropContainer_C",
}
local jig = require("mirror.jig")
local uiremove = require("mirror.uiremove")
-- uid -> count last seen in a shared container (what a take removed = that minus what's left)
local count_seen = {}
local function note_items(comp)
    for _, it in ipairs(jig.contents_of(comp)) do
        if it.uid and it.da then da_of[it.uid], count_seen[it.uid] = it.da, it.count or 1 end
    end
end
-- Guest: what each take removed ("<id> <uid as sent>" -> { da, n, at, uid = mine }): the host answers "L" when its copy
-- has none of it (the host took it at the same moment, or this game's copy had an item the host's world doesn't) and
-- this game takes it back out of the inventory - else the item existed twice.
local sent_takes = {}
-- Host: "<id> <uid>" -> { at, left } when some of that item left the container (left 0: all of it): another guest's take
-- of the same one is not one of another item of its kind (two guests took one backpack, the host pulled a second one out
-- of the crate for it, 2026-12-29), and a refusal for it is certain ("L .. *"), somebody has it
loot._gone, loot._gone_n = {}, 0
loot._GONE_S = 120
local game = require("mirror.game")
local ghost = require("mirror.ghost")
local crumb = require("mirror.crumb")
local now = 0.0
local opened_at, reopened = {}, {}
-- guest: when the host's list of a container came, and when this game last asked for it
local list_at, asked_at = {}, {}
local FRESH = 3.0
local pushed = {}
local push_q = {}
local host_list = {}
-- Guest: the host's ack in its last list per container, and a re-check 1 s after taking a list over
-- (a player saw an item kept by the take-over gone until the next host push, 8 s later)
local host_ack, recheck = {}, {}
local opened = {}
local asked = {}
local synced = {}
local apply_q = {}
-- Guest: last event number sent per container, and items the host had no room for (kept here only).
local seq, pending, held = 0, {}, {}
-- Host: last guest event number applied per container.
local ack = {}
local function next_seq(id)
    seq = seq + 1
    if role ~= "host" then pending[id] = seq end
    return seq
end
local function mark_dirty(id, comp)
    if role ~= "host" or not util.valid(comp) or not ghost.get() then return end
    local q = push_q[id]
    if q then q.comp = comp else push_q[id] = { comp = comp, at = now + 0.5 } end
end
local function release(id, uid)
    local h = held[id]
    if not h or not h[uid] then return end
    h[uid] = nil
    if next(h) == nil then held[id] = nil end
end

local function list_add(id, uid, da, count, dx, dy, inside, place)
    local list = host_list[id]
    if not list or synced[id] then return end
    for _, w in ipairs(list) do if w.uid == uid then return end end
    local at, parent = #list + 1, nil
    if place.holder then
        for i, w in ipairs(list) do
            if w.uid == place.holder or w.uid == alias[place.holder] then parent = i; break end
        end
    end
    list[at] = { uid = uid, da = da, count = tonumber(count) or 1, dx = tonumber(dx) or 0, dy = tonumber(dy) or 0,
                 cell = place.cell, rot = place.rot, slot = place.slot, parent = parent }
    local sub = (inside and inside ~= "") and jig.decode(inside) or {}
    for i = 2, #sub do
        local w = sub[i]
        if w.parent then w.parent = at + w.parent - 1 end
        list[#list + 1] = w
    end
end
local function list_take(id, uid, left)
    local list = host_list[id]
    if not list or synced[id] then return end
    local at
    for i, w in ipairs(list) do if w.uid == uid then at = i; break end end
    if not at then return end
    if left > 0 then list[at].count = left; return end
    local drop, place, out = { [at] = true }, {}, {}
    for i, w in ipairs(list) do
        if w.parent and drop[w.parent] then drop[i] = true end
        if not drop[i] then
            out[#out + 1] = w
            place[i] = #out
            if w.parent then w.parent = place[w.parent] end
        end
    end
    host_list[id] = out
end

loot._on = true   -- (loot.stop: this copy's guest left, or co-op ended; its hooks still fire)
local function shared() return loot._on and (role == "host" or (session and session.in_world())) end
local function traded() if session and session.checkpoint and shared() then session.checkpoint("loot") end end
-- Every take and put-in needs a save soon on both sides: the guest's save keeps what it took, the host's
-- save keeps the container without it. World loot only saved on the guest's side was a dupe: the host
-- quit or crashed, its containers came back full and the guest still had the items.
-- (Q asks, C is a full list, M a rearrange, R a rejection: nothing changed hands.)
local function is_trade(p)
    return p:find("^[QCMR] ") == nil
end
channel.send = function(self, p) if is_trade(p) then traded() end return events.send(self, p) end

local uid_str, full_path = jig.uid_str, jig.full_path

-- A car's trunk is a container that moves: by position the host often didn't find the guest's car (parked a
-- little differently, or driven since) and the take was lost - the item stayed in the host's trunk AND the
-- guest's bag. Cars go by the host's car name (vehicles.lua pairs the names on both games).
local VEHICLE = "/Game/Blueprints/Vehicles/BP_VehicleMaster.BP_VehicleMaster_C"
local veh_cls, veh_miss, car_by_class = nil, 0, {}
local function is_car(actor)
    local cls
    pcall(function() cls = actor:GetClass() end)
    local a = util.addr(cls)
    if a and car_by_class[a] ~= nil then return car_by_class[a] end
    if not util.valid(veh_cls) and os.clock() >= veh_miss then
        veh_cls = StaticFindObject(VEHICLE)
        if not util.valid(veh_cls) then veh_cls, veh_miss = nil, os.clock() + 10 end
    end
    if not util.valid(veh_cls) then return false end
    local yes = false
    pcall(function() yes = actor:IsA(veh_cls) == true end)
    if a then car_by_class[a] = yes end
    return yes
end

local function id_of(actor)
    if is_car(actor) then
        local v = require("mirror.vehicles")
        local n = v.peer_name_of and v.peer_name_of(actor)
        if n and n ~= "" then return "car:" .. n end
    end
    local cls = util.class_name(actor)
    local l = actor:K2_GetActorLocation()
    return string.format("%s@%d,%d,%d", cls, math.floor(l.X / 10 + 0.5), math.floor(l.Y / 10 + 0.5), math.floor(l.Z / 10 + 0.5))
end

local function comp_of(actor)
    local c
    pcall(function() c = actor.BP_JigMultiplayer end)
    return util.valid(c) and c or nil
end

-- A container component kept from an earlier frame (list up to 120 s old, queue, opened), or nil when
-- it's gone. IsValid alone passes a component whose actor is being destroyed (a picked-up buildable, a
-- despawned car), or a new object at a freed one's address - calls on it can walk junk (report 122034:
-- native crash in UE4SS property lookup during loot, the host ahead-loading right after a guest joined).
local function still(id, comp)
    if not util.valid(comp) then return nil end
    local owner, ok = nil, false
    pcall(function()
        owner = comp:GetOwner()
        ok = util.valid(owner) and not owner:IsActorBeingDestroyed()
    end)
    if not ok then return nil end
    local idok, now_id = pcall(id_of, owner)
    return (idok and now_id == id) and comp or nil
end

local function count_of(comp, uid)
    local n = 0
    pcall(function()
        util.each(comp.MainJigContainers, function(_, c)
            util.each(c:get()[ITEMS], function(_, it)
                local item = it:get()
                if uid_str(item[UID]) == uid then n = n + (item[INFO][COUNT] or 0) end
            end)
        end)
    end)
    return n
end

loot._put_seq = {}   -- my uid -> the action number of its last put-in
local function forget(mine, theirs)
    if theirs then alias[theirs], added_once[theirs] = nil, nil end
    if mine then
        loot._put_seq[mine] = nil
        rev[mine], added_once[mine], put_sent[mine], put_into[mine], da_of[mine] = nil, nil, nil, nil, nil
        paired_in[mine] = nil
    end
end
local function pair_up(id, mine, theirs) alias[theirs], rev[mine], paired_in[mine] = mine, theirs, id end
-- (their item may be paired with another one of mine by now: that pairing stays)
local function unpair(mine)
    local theirs = rev[mine]
    forget(mine, theirs and alias[theirs] == mine and theirs or nil)
end
-- A bag, tin or gun leaves with what is in it, and only the bag's own take is told: what was inside stayed paired
-- with the other game's items. Put into any shared container later, it was dropped as an item already there, and
-- the host's next list removed it (report 2026-12-28: scopes, magazines and a rifle gone from the gun lockers).
-- After the frame's takes, every pairing of an item that isn't in its container any more goes.
local left_from = {}
local function let_go()
    if next(left_from) == nil then return end
    local list = left_from
    left_from = {}
    for id, comp in pairs(list) do
        if util.valid(comp) then
            local here, gone = {}, {}
            for _, it in ipairs(jig.contents_of(comp)) do here[it.uid] = true end
            for uid, at in pairs(paired_in) do if at == id and not here[uid] then gone[#gone + 1] = uid end end
            for _, uid in ipairs(gone) do unpair(uid); count_seen[uid] = nil end
        end
    end
end

function loot._gone_of(id, uid)
    local g = loot._gone[id .. " " .. uid]
    return g and now - g.at < loot._GONE_S and g or nil
end
local last_removed = { key = nil, at = -100 }
local function removed(actor, uid)
    local comp = comp_of(actor)
    if not comp then return end
    local ok, id = pcall(id_of, actor)
    if not ok then return end
    local left = count_of(comp, uid)
    -- One removal fires both JigMP_OnItemRemoved and JigMP_OnMainContainerItemRemoved: the echo reached the
    -- host as a second take of an item already gone there, and its "L" took the item back out of the guest's
    -- bag (2026-10-25 reports: every take refunded as "someone else took that at the same moment").
    local key = id .. " " .. uid .. " " .. left
    if last_removed.key == key and now - last_removed.at < 0.25 then return end
    last_removed.key, last_removed.at = key, now
    if left == 0 then left_from[id] = comp end
    local da = da_of[uid]
    local sent_uid = rev[uid] or uid
    if role ~= "host" and held[id] and held[id][sent_uid] then
        -- the host had no room for it (R): it is only in my copy, taking it back is mine alone. Sent, the host
        -- matched it by kind and took its own same item out, or found none and had me give it back - lost either
        -- way (T10 audit 2026-10-31)
        count_seen[uid] = left > 0 and left or nil
        if left == 0 then release(id, sent_uid); forget(uid, rev[uid]) end
        log.info("loot: took back an item the host had no room for in " .. id .. " - only in my copy, nothing to tell")
        return
    end
    if role ~= "host" and da then
        local n = (count_seen[uid] or (left + 1)) - left
        if n > 0 then sent_takes[id .. " " .. sent_uid] = { da = da, n = n, at = now, uid = uid } end
    end
    if role == "host" then
        if loot._gone_n > 300 then
            loot._gone_n = 0
            for k, g in pairs(loot._gone) do
                if now - g.at > loot._GONE_S then loot._gone[k] = nil else loot._gone_n = loot._gone_n + 1 end
            end
        end
        local g = { at = now, left = left }
        loot._gone[id .. " " .. uid], loot._gone[id .. " " .. sent_uid] = g, g
        loot._gone_n = loot._gone_n + 1
    end
    -- how many this take moved, when this game knew the count before it: the other game removes that many, not
    -- down to my "left" (T10 audit 2026-10-31: both took part of one stack within a round trip - 10, host 3, guest
    -- 4 - and "left 6" made the host remove 1, the host's "left 7" nothing on the guest: 13 items from 10)
    local moved = count_seen[uid] and (count_seen[uid] - left) or 0
    count_seen[uid] = left > 0 and left or nil
    channel:send(string.format("%s %s %d %d", id, sent_uid, left, next_seq(id))
        .. (da and (" " .. da .. (moved > 0 and (" " .. moved) or "")) or ""))
    stats.sent = stats.sent + 1
    if left == 0 then release(id, uid) end
    mark_dirty(id, comp)
    if left == 0 then forget(uid, rev[uid]) end
    log.debug(string.format("loot: took %s from %s (%d left there)", uid, id, left))
end
-- Sent the next frame (flush_eaten): the game's UI removing an item it couldn't place fires these events too,
-- and the hook that says so (uiremove) runs only after them - UE4SS runs a Blueprint "pre" hook after the body.
local eaten = {}
local function on_removed(self, ItemUID)
    if applying or not shared() then return end
    local actor = self:get()
    local uid
    pcall(function() uid = uid_str(ItemUID:get()) end)
    if uid and util.valid(actor) then eaten[#eaten + 1] = { actor = actor, uid = uid } end
end
-- Host: another guest's copy took this item out of `actor` in a way that fires no event (a bag or gun, whole): my
-- guest hears of it now, not with a list seconds later - until then it could take the same one again.
function loot._took_whole(actor, uid)
    if role == "host" and shared() then eaten[#eaten + 1] = { actor = actor, uid = uid } end
end

-- Dropping an item onto a stack of the same item (SERVER_RequestStackItem) moves the count with no
-- removed/added event: taken onto a stack in the bag, the host never heard of it and its next list put
-- the item back - every try copied the stack (nails, 2026-10-25). Put onto a container's stack, the
-- host never got it. Looked at the next frame (the hook may run before the game did the move):
-- out of a shared container it is a take, onto a stack in one an "N" (count up).
local stacks = {}
local function stack_up(actor, uid, have)
    local comp = comp_of(actor)
    local ok, id = pcall(id_of, actor)
    if not (comp and ok) then return end
    have = have or count_of(comp, uid)
    local was = count_seen[uid]
    if not was and host_list[id] then
        local theirs = rev[uid] or uid
        for _, w in ipairs(host_list[id]) do if w.uid == theirs then was = w.count or 1; break end end
    end
    if not was then
        log.warn("loot: something was stacked onto an item in " .. id .. " whose count wasn't known here - not sent")
        count_seen[uid] = have > 0 and have or nil
        return
    end
    local n = have - was
    if n <= 0 then return end
    count_seen[uid] = have
    local da = da_of[uid] or ""
    channel:send(string.format("N %s %s %d %d %s", id, rev[uid] or uid, n, next_seq(id), da))
    stats.put = stats.put + 1
    mark_dirty(id, comp)
    log.info(string.format("loot: stacked %d %s onto a stack in %s - telling the other game", n, da:match("[%w_]+$") or "item", id))
end
local function flush_stacks()
    if not stacks[1] then return end
    local list = stacks
    stacks = {}
    for _, s in ipairs(list) do
        local from_owner, to_owner
        if util.valid(s.from) then pcall(function() from_owner = s.from:GetOwner() end) end
        if util.valid(s.to) then pcall(function() to_owner = s.to:GetOwner() end) end
        if util.valid(from_owner) and loot.is_shared(from_owner) and not util.same(from_owner, game.player()) then
            removed(from_owner, s.dropped)
        elseif util.valid(from_owner) and not util.same(from_owner, game.player()) then
            -- a zombie body: the item kind is the receiving stack's (a merged one is gone now), or for a split
            -- the part that stayed behind
            local look, want = s.split and s.from or s.to, s.split and s.dropped or s.receiver
            if util.valid(look) then
                for _, it in ipairs(jig.contents_of(look)) do
                    if it.uid == want then require("mirror.corpses").stack_take(from_owner, it.da); break end
                end
            end
        end
        -- (a split's new stack comes through the container's "added" event as a put-in)
        if not s.split and util.valid(to_owner) and loot.is_shared(to_owner) and not util.same(to_owner, game.player()) then
            stack_up(to_owner, s.receiver)
        end
    end
end
local function on_stack(FromCom, ToComp, DroppedUID, ReceiverUID)
    if applying or not shared() then return end
    local s = {}
    pcall(function() s.from, s.to = FromCom:get(), ToComp:get() end)
    pcall(function() s.dropped, s.receiver = uid_str(DroppedUID:get()), uid_str(ReceiverUID:get()) end)
    if s.dropped and s.receiver then stacks[#stacks + 1] = s end
end
-- Splitting a stack (the split slider) lowers the old stack with ServerUpdateCountByUID - no removed event
-- either: split out of a container into the bag, the host kept the whole stack (a copy); split inside a
-- container, the host got the new stack and kept the old one whole. The old stack's new count goes as a take.
local function on_split(FromComp, ToComp, ItemUID)
    if applying or not shared() then return end
    local s = { split = true }
    pcall(function() s.from, s.to = FromComp:get(), ToComp:get() end)
    pcall(function() s.dropped = uid_str(ItemUID:get()) end)
    if s.dropped then stacks[#stacks + 1] = s end
end
-- Rounds dropped onto a magazine (an item whose asset has a ContainerCapacity) go through the game's capacity
-- handler: it tops up the stack inside, or makes one there when the drop is more than the room, and lowers or
-- removes the dropped stack - no removed/added event (decompiled ServerFunc_HandleMoveToCapacityContainer:
-- RemoveGetInfo and count writes). A magazine in a shared container filled from the bag lost the rounds: the host
-- never heard and its next list put the magazine back as it was. The handler runs for every move between two
-- inventories: looked at the next frame, and only when the dropped item didn't land in the other one (then the
-- move's own events tell it).
local fills = {}
local function on_fill(FromComp, ToComp, ItemUID, ToContainerUID)
    if applying or not shared() then return end
    local f = {}
    pcall(function() f.from, f.to = FromComp:get(), ToComp:get() end)
    pcall(function() f.uid, f.into = uid_str(ItemUID:get()), uid_str(ToContainerUID:get()) end)
    if f.uid and f.into then fills[#fills + 1] = f end
end
local function flush_fills()
    if not fills[1] then return end
    local list = fills
    fills = {}
    local function theirs(o) return util.valid(o) and loot.is_shared(o) and not util.same(o, game.player()) end
    for _, f in ipairs(list) do
        if util.valid(f.to) and (util.same(f.from, f.to) or count_of(f.to, f.uid) == 0) then
            local from_owner, to_owner
            if util.valid(f.from) then pcall(function() from_owner = f.from:GetOwner() end) end
            pcall(function() to_owner = f.to:GetOwner() end)
            if theirs(from_owner) then
                local was, left = count_seen[f.uid], count_of(f.from, f.uid)
                if (was and left < was) or (not was and left == 0) then removed(from_owner, f.uid) end
            end
            local ok, id = pcall(id_of, to_owner)
            if theirs(to_owner) and ok then
                -- (only a stack inside an item: a move within one container runs the handler too, its target the
                -- container's own grid, where an item this game holds no count for isn't a new one)
                for _, it in ipairs(jig.contents_of(f.to)) do
                    if it.parent and it.mother == f.into and it.uid ~= f.uid then
                        if count_seen[it.uid] then
                            stack_up(to_owner, it.uid, it.count)
                        elseif not rev[it.uid] and synced[id] then
                            -- made inside by the handler (an empty magazine, more rounds than its room): a put-in
                            add_q[#add_q + 1] = { uid = it.uid, id = id, comp = f.to, da = it.da, count = it.count,
                                                  dur = { X = it.dx, Y = it.dy } }
                        end
                    end
                end
            end
        end
    end
end

local function find(id)
    if id:sub(1, 4) == "car:" then
        local v = require("mirror.vehicles")
        return v.car_named and v.car_named(id:sub(5)) or nil
    end
    return util.find_by_id(id, 100)
end

-- Host: a guest's take / put-in for a container this game can't find right now (not loaded here, a car not
-- paired yet) is kept and tried again - dropped, the item was in the host's container and the guest's bag.
-- Not acked until it's applied, so the guest never takes over a host list that still holds what it took.
-- A put-in is refunded after LATER_S. A take has no refund (the guest already has the item), so it waits until
-- the container shows up; only the cap drops the oldest one.
local later, later_in = {}, 0.0
local LATER_S = 600
local LATER_MAX = 200
-- Kept changes are on disk too (mirror_coop_loot_kept.txt in the mod's own folder, "<world>\t<kind>\t<id>\t<payload>"
-- lines): only in memory, a put-in for a container the host hadn't loaded went with the session - out of the guest's
-- bag and never in the host's container. A later game applies the lines of the world it plays when their container
-- shows up (the main copy, the guest needn't be here). Car trunks stay memory-only: a car's name is new each load.
-- A put-in is handed back (R) only once the host stood at the container's place and it isn't in this world.
local KEPT_FILE = "mirror_coop_loot_kept.txt"
local NEAR_R, NEAR_S, LOAD_R = 3000, 20, 30000   -- (cm, s, cm)
local kept = nil     -- shared by the 3-4 player copies: { lists = { [loot module] = its later }, left = {}, loaded }
local orphan = nil   -- set while a change from an earlier game is applied: { failed } (no acks, no R to today's guest)
local function kept_t()
    if kept then return kept end
    local init = { lists = {}, left = {}, loaded = false }
    local ok, p = pcall(require, "mirror.peers")
    kept = ok and type(p) == "table" and p.shared and p.shared("loot_kept", init) or init
    return kept
end
local function world_key() return util.world_key(session) end
local function kept_file()
    local ok, d = pcall(function() return require("mirror.localdir").get() end)
    return ok and d and (d .. "\\" .. KEPT_FILE) or nil
end
local function lasting(x) return x.w ~= nil and x.id:sub(1, 4) ~= "car:" and not x.p:find("[\t\r\n]") end
local function load_kept()
    local k = kept_t()
    if k.loaded then return end
    local path = kept_file()
    if not path then return end
    k.loaded = true
    for line in (fs.read(path) or ""):gmatch("[^\r\n]+") do
        local w, kind, id, p = line:match("^([^\t]+)\t([ATND])\t([^\t]+)\t(.+)$")
        -- (no cap: a line left out here was gone from the file at the next save - each game adds at most LATER_MAX)
        if p then k.left[#k.left + 1] = { k = kind, id = id, p = p, t = now, w = w } end
    end
    if k.left[1] then log.info(string.format("loot: %d kept container change(s) from an earlier game - applied when their container shows up", #k.left)) end
end
local function save_kept()
    local k, path = kept_t(), kept_file()
    k.lists[loot] = later
    if not (path and k.loaded) then return end
    local out = {}
    local function put(x) if lasting(x) then out[#out + 1] = x.w .. "\t" .. x.k .. "\t" .. x.id .. "\t" .. x.p end end
    for _, x in ipairs(k.left) do put(x) end
    for _, list in pairs(k.lists) do for _, x in ipairs(list) do put(x) end end
    if not fs.write(path, #out > 0 and (table.concat(out, "\n") .. "\n") or "") then
        log.error("loot: couldn't write " .. path .. " - kept container changes are only in memory until the game closes")
    end
end
-- a kept put-in this world won't apply: the guest keeps the item in its own copy (R), never neither of us
local function refund_put(payload)
    local id, uid, da, s = payload:match("^A (%S+) (%S+) (%S+) %S+ %S+ %S+ (%d+)")
    if id then channel:send("R " .. id .. " " .. uid .. " " .. da .. " " .. s) end
end
-- the host couldn't take a put-in: today's guest is told (R); one from an earlier game stays kept for the next try
local function refuse(id, uid, da, s)
    if role ~= "host" then return end
    if orphan then orphan.failed = true; return end
    loot._refused[id .. " " .. uid] = true
    channel:send("R " .. id .. " " .. uid .. " " .. da .. " " .. s)
end
-- host: "<id> <uid>" of the guest's put-ins refused here, until the same item is put there again. The guest may take one
-- back out before it hears: that take is of an item this world never had - taken by its kind it removed the host's
-- own, or the guest was told to give its own back (lost).
loot._refused = {}
-- guest: a refused item is only in my copy and goes with it when I leave. It goes back into the bag with the game's own
-- Ctrl+click on its slot (the game checks the room), which needs the window still open; otherwise it stays, held, and
-- the notice says to take it out.
loot._back = {}
function loot._hand_back(id, uid, name)
    local mine = alias[uid] or uid
    local comp = still(id, opened[id])
    if not comp then
        local actor = find(id)
        comp = actor and comp_of(actor)
    end
    local here = not comp
    for _, it in ipairs(comp and jig.contents_of(comp) or {}) do if it.uid == mine then here = true; break end end
    -- (taken back out before the host's answer came: nothing here to hold)
    if not here then return end
    held[id] = held[id] or {}
    held[id][uid] = true
    -- (a refused stack-up onto a stack of the host's: only part of it is mine - left to the player, as before)
    if comp and not alias[uid] then
        local out = {}
        pcall(function() comp:FindItemByUID(jig.guid(mine), out) end)
        if util.valid(out.Found) then require("mirror.padinv").quick_take(out.Found) end
    end
    loot._back[#loot._back + 1] = { id = id, uid = uid, name = name, at = now + 0.5 }
end
function loot._back_step()
    if not loot._back[1] then return end
    local list = loot._back
    loot._back = {}
    for _, b in ipairs(list) do
        if now < b.at then loot._back[#loot._back + 1] = b
        elseif held[b.id] and held[b.id][b.uid] then
            require("mirror.notify").show("The host's copy of that container had no room for your " .. b.name ..
                ". Take it back out, or it stays only on your screen.", "bad", "loot_rejected")
        else
            require("mirror.notify").show("The host's copy of that container had no room for your " .. b.name ..
                " - it's back in your bag.", "info", "loot_rejected")
        end
    end
end
loot._KIND = { A = "put-in", T = "take", N = "stack-up", D = "repair" }   -- (what a kept change is, for the log)
local function keep_for_later(kind, id, payload)
    if role ~= "host" then return false end
    for _, x in ipairs(later) do if x.p == payload then return true end end
    if #later >= LATER_MAX then
        -- a repair goes first, then a take: dropped it leaves a copy behind, a dropped put-in or stack-up loses the
        -- guest's item
        local drop, take = nil, nil
        for i, y in ipairs(later) do
            if y.k == "D" then drop = i; break end
            if y.k == "T" and not take then take = i end
        end
        local x = table.remove(later, drop or take or 1)
        log.warn(string.format("loot: too many kept changes - dropped the oldest %s for %s%s", loot._KIND[x.k] or "change", x.id,
            x.k == "A" and " (the other player keeps that item)" or ""))
        if x.k == "A" then refund_put(x.p) end
    end
    local x = { k = kind, id = id, p = payload, t = now, w = world_key() }
    later[#later + 1] = x
    log.info(string.format("loot: %s for %s - container not found here yet, kept to apply when it is", loot._KIND[kind] or "change", id))
    if lasting(x) then load_kept(); save_kept() end
    return true
end

local function acked(id, s, comp)
    s = tonumber(s)
    if role ~= "host" or not s then return end
    -- (an earlier game's action number means nothing to today's guest: acked, it took over lists too early)
    if orphan then mark_dirty(id, comp); return end
    if s > (ack[id] or 0) then ack[id] = s end
    mark_dirty(id, comp)
end

-- host: "<id> <uid>" -> when this guest's take emptied it (a repeat of it is an echo, not a race)
local emptied, emptied_n = {}, 0
local function apply(payload)
    if not shared() then return end
    local id, uid, left, s, da, moved = payload:match("^(%S+) (%S+) (%d+) ?(%d*) ?(%S*) ?(%d*)$")
    if not id then return end
    moved = tonumber(moved)
    list_take(id, uid, tonumber(left) or 0)
    local actor = find(id)
    local comp = actor and comp_of(actor)
    if not comp then
        stats.missing = stats.missing + 1
        keep_for_later("T", id, payload)
        return
    end
    acked(id, s, comp)
    local theirs = uid
    if role == "host" then
        -- (contents not rolled here yet: roll them first, or every take would look like one of an item not here)
        local slots = 0
        pcall(function() slots = comp.MainJigContainers:GetArrayNum() end)
        if slots == 0 then pcall(jig.generate, comp) end
    end
    local gone = role == "host" and loot._gone_of(id, theirs)
    local taken = gone and gone.left == 0
    local have = count_of(comp, uid)
    if have == 0 and alias[uid] then uid = alias[uid]; have = count_of(comp, uid) end
    if have == 0 and loot._refused[id .. " " .. theirs] then
        log.info("loot: the other player took back what there was no room for in " .. id .. " - it was never here")
        return
    end
    if have == 0 and da ~= "" then
        -- no pairing for that uid: the same kind of item in that container (the biggest stack, which can give
        -- what was taken)
        local best, inside
        local all, holds = jig.contents_of(comp), {}
        for _, it in ipairs(all) do if it.parent then holds[it.parent] = true end end
        -- (that very item was here and is gone: somebody else has it. Pills are as good from another stack; a bag or a
        -- loaded gun is not another one, that would take somebody's things with it)
        for i, it in ipairs(all) do
            if it.da == da and not it.parent and not (taken and (holds[i] or jig.is_bag(it.da)))
               and (not best or (it.count or 1) > (best.count or 1)) then best = it end
            -- (never a part of something, a gun's magazine, nor one that holds things itself: those would go with it)
            if it.da == da and it.parent and not holds[i] and (not inside or (it.count or 1) > (inside.count or 1))
               and jig.is_bag(all[it.parent].da) then inside = it end
        end
        best = best or inside   -- (none lies loose: the one in a bag there, rather than pulling it out of the guest's again)
        if best then
            pair_up(id, best.uid, theirs)
            uid, have = best.uid, best.count or 1
            log.info("loot: matched the other player's take in " .. id .. " by item (" .. (da:match("[%w_]+$") or da) .. ")")
        end
    end
    if tonumber(left) == 0 then
        -- the guest's own uid this item was added for (its put): the guest learned the host's uid from a list and
        -- took it by that one - left paired, the same bag put back was "already added" and never arrived
        local orig = rev[uid]
        forget(uid ~= theirs and uid or nil, theirs)
        if orig and orig ~= theirs then forget(uid, orig) end
    end
    -- this same item was just taken out by this guest's own earlier message (an echo): nothing to give back
    if have == 0 and role == "host" and now - (emptied[id .. " " .. theirs] or -100) < 5.0 then return end
    if have == 0 and role == "host" then
        -- none of it here: taken here at the same moment, or the guest's copy had it and this world doesn't.
        -- The host's world decides: the guest gives it back.
        channel:send("L " .. id .. " " .. theirs .. (taken and " *" or ""))
        stats.lost = (stats.lost or 0) + 1
        log.info("loot: the other player took " .. ((da ~= "" and da or "?"):match("[%w_]+$") or "?") .. " from " .. id
            .. " - none of it here (taken here at the same moment?) - they give it back")
        return
    end
    local take = moved and moved > 0 and math.min(moved, have) or (have - (tonumber(left) or 0))
    if take <= 0 then return end
    applying = true
    local ok, err = jig.take(comp, uid, take, have)
    applying = false
    if ok and err == "whole" and role == "host" then
        pcall(function() require("mirror.peers").relay("mirror.loot", loot, function(m) m._took_whole(actor, uid) end) end)
    end
    if ok and role == "host" and moved and moved > have then
        -- part of it was taken here at the same moment: the guest gives back what this world didn't have
        channel:send("L " .. id .. " " .. theirs .. " " .. (moved - have) .. (gone and " *" or ""))
        stats.lost = (stats.lost or 0) + 1
        log.info(string.format("loot: the other player took %d from %s - only %d here (taken here at the same moment?) - they give %d back",
            moved, id, have, moved - have))
    end
    if ok then count_seen[uid] = (have - take) > 0 and (have - take) or nil end
    if ok and tonumber(left) == 0 then
        if emptied_n > 200 then
            -- only the old ones go: clearing all of them dropped one a few seconds old, and its echo, taken for a
            -- take of an item not here, made the guest give a real item back (one every 200 emptied, T18)
            emptied_n = 0
            for k, at in pairs(emptied) do if now - at >= 5.0 then emptied[k] = nil else emptied_n = emptied_n + 1 end end
        end
        emptied[id .. " " .. theirs], emptied_n = now, emptied_n + 1
    end
    stats.applied = stats.applied + 1
    log.info(string.format("loot: the other player took %d from %s - removed here%s", take, id,
        ok and "" or (" FAILED: " .. tostring(err))))
end

-- Why an item put into a shared container wasn't sent, by uid: said if the host's next list then removes it here
-- (DBG-20261112-001: a guest's put into a car trunk was never sent and vanished, with no line saying why)
loot._add_skip, loot._add_skip_n = {}, 0
function loot._skipped(uid, why)
    if loot._add_skip_n >= 2000 then loot._add_skip, loot._add_skip_n = {}, 0 end
    if not loot._add_skip[uid] then loot._add_skip_n = loot._add_skip_n + 1 end
    loot._add_skip[uid] = why
end
local function on_added(self, ItemUID, ItemInfo)
    if applying or not shared() then return end
    local actor = self:get()
    local uid, da, count, dur
    pcall(function() uid = uid_str(ItemUID:get()) end)
    local comp = comp_of(actor)
    if not comp then if uid then loot._skipped(uid, "its container had no inventory component") end; return end
    if not uid then return end
    local ok, id = pcall(id_of, actor)
    if not ok then loot._skipped(uid, "its container has no id: " .. tostring(id)); return end
    -- (one add fires two added events on the same container; the same item put into another container within the
    -- second is the player moving it on - dropped as a repeat, it was in neither game's copy once the host's list came)
    if now - (put_sent[uid] or -10) < 1.0 and put_into[uid] == id then return end
    if ItemInfo then
        pcall(function()
            local info = ItemInfo:get()[INFO]
            da = full_path(info[ITEM_ID])
            count = info[COUNT]
            local d = info[DURABILITY]
            dur = { X = d.X, Y = d.Y }
        end)
    else
        for _, it in ipairs(jig.contents_of(comp)) do
            if it.uid == uid then da, count, dur = it.da, it.count, { X = it.dx, Y = it.dy }; break end
        end
    end
    if not da then loot._skipped(uid, "no item data in the add event"); return end
    da_of[uid], count_seen[uid] = da, tonumber(count) or 1
    put_sent[uid], put_into[uid] = now, id
    -- Sent next frame: moving an item inside the container fires this "added" event too - the move hook
    -- (on_moved, same frame) cancels it, so a rearrange never adds a copy on the other side.
    add_q[#add_q + 1] = { uid = uid, id = id, comp = comp, da = da, count = count, dur = dur }
end

-- An item put in here that is still paired in another container: it left that one with no event this game saw. The
-- other game still has it there, so it is told of that take too - the put alone would leave it in both.
function loot._left_unseen(uid, id, da)
    local from, theirs = paired_in[uid], rev[uid]
    local mine = alias[theirs] == uid
    unpair(uid)
    if not mine or not from or from == id then return end
    local comp = still(from, opened[from])
    if not comp then
        local actor = find(from)
        comp = actor and comp_of(actor)
    end
    -- (a container that's gone here took its contents with it on the other game too: a take would wait there for good)
    if not comp or count_of(comp, uid) > 0 then return end
    channel:send(string.format("%s %s 0 %d", from, theirs, next_seq(from)))
    stats.sent = stats.sent + 1
    mark_dirty(from, comp)
    log.info(string.format("loot: %s left %s without an event - telling the other game", (da or "?"):match("[%w_]+$") or "an item", from))
end

local function flush_adds()
    local q = add_q
    add_q = {}
    for _, e in ipairs(q) do
        if moved[e.uid] then
            loot._skipped(e.uid, "taken for a move inside the container")
            put_sent[e.uid], put_into[e.uid] = nil, nil
        elseif rev[e.uid] and paired_in[e.uid] == e.id and alias[rev[e.uid]] == e.uid then
            -- still paired with the other game's item in this very container: an add this game made for the other game
            -- (its event came late) - nothing to tell. Looked at here, not in the event: dragged here straight out of
            -- another shared container, the item is still paired in that frame and its take (flush_eaten, let_go,
            -- before this) lets the pairing go - then it's a put. Dropped in the event, the host took it out of the
            -- first container, never got it in the second, and its next list removed it here too (report 2026-12-26:
            -- "my friend is dragging items in storages and the items keep disappearing")
            loot._skipped(e.uid, "taken for the other game's item " .. tostring(rev[e.uid]))
            put_sent[e.uid], put_into[e.uid] = nil, nil
        elseif util.valid(e.comp) then
            local id, uid, da, count, dur = e.id, e.uid, e.da, e.count, e.dur
            if rev[uid] then loot._left_unseen(uid, id, da) end
            local inside = jig.subtree(e.comp, uid)
            local me = inside and inside[1] or {}
            -- where it sits in the grid (cell:rotated:container[:holder]) so the other game puts it in the same spot;
            -- holder: the item whose compartment it went into (an ammo tin in a crate), as the other game knows it.
            -- Without it the other game looked only at the container's own grids: the item landed loose in the
            -- crate, or nowhere, and the host's next list took it out of the tin here (user 2026-11-03: "vanish")
            local holder = me.parent and me.holder and (":" .. (rev[me.holder] or me.holder)) or ""
            local s = next_seq(id)
            loot._put_seq[uid] = s
            channel:send(string.format("A %s %s %s %d %.3f %.3f %d %d:%d:%d%s", id, uid, da, count or 1, dur and dur.X or 0, dur and dur.Y or 0, s,
                me.cell or -1, me.rot and 1 or 0, me.slot or -1, holder)
                .. (jig.worth_sending(inside) and (" " .. jig.encode(inside)) or ""))
            mark_dirty(id, e.comp)
            stats.put = stats.put + 1
            -- (a take out of another container in this frame forgot what the event noted: a stack-up onto it later
            -- needs its count)
            -- (what is in it as well: a part taken out again before the host's next list went out without its kind, and
            -- the host's "none here" (L) couldn't be followed - it stayed in both games)
            for _, x in ipairs(inside or {}) do if x.uid and x.da then da_of[x.uid], count_seen[x.uid] = x.da, x.count or 1 end end
            da_of[uid], count_seen[uid] = da, tonumber(count) or 1
            put_sent[uid], put_into[uid] = put_sent[uid] or now, id
            log.info(string.format("loot: put %s x%d into %s - telling the other game", da:match("[^%.]+$") or da, count or 1, id))
        end
    end
    moved = {}
end

-- is_main asks IsA of these only: Container, Display and BatteryCharger are children of Buildable_MASTER
-- (object dump), their own entries in MAIN are there for their hooks.
local MAIN_ROOTS = {}
for _, p in ipairs(MAIN) do
    if not (p:find("BuildableMaster_Container", 1, true) or p:find("BuildableMaster_Display", 1, true)
            or p:find("Buildable_BatteryCharger", 1, true)) then MAIN_ROOTS[#MAIN_ROOTS + 1] = p end
end
local main_cls = {}
local function is_main_uncached(actor)
    for _, p in ipairs(MAIN_ROOTS) do
        local c = main_cls[p]
        local yes = false
        if util.valid(c) then pcall(function() yes = actor:IsA(c) == true end) end
        if yes then return true end
    end
    return false
end
-- Answer per class (by class address, checked by name: a freed class's address can come back as another).
-- Several MAIN classes are usually not loaded at all (tents, stations, lock/tool containers) and each
-- StaticFindObject miss costs ~15 ms: they were looked up again every 10 s and "not a container" was never
-- kept while one was missing - every pass over the ~3000 inventory components redid up to 12 IsA each and
-- hitched 30-90 ms ("perf: loot took"). Now a class's "no" is final once the missing ones were looked up
-- after that class was first seen (its parents load with it, so a later-loading MAIN class can't be one of
-- them); until then it's "no for now" (as before) and one lookup round runs, one class per frame.
local main_by_class, first_seen = {}, {}
local round_at, round_q, round_due = -1, nil, false
local function main_round_tick()
    if not round_q then
        if not round_due then return end
        round_due = false
        round_q = { at = os.clock(), i = 0 }
    end
    local i = round_q.i + 1
    while MAIN_ROOTS[i] and util.valid(main_cls[MAIN_ROOTS[i]]) do i = i + 1 end
    local p = MAIN_ROOTS[i]
    if not p then round_at, round_q = round_q.at, nil; return end
    round_q.i = i
    local c = StaticFindObject(p)
    if util.valid(c) then main_cls[p] = c end
end
local function is_main(actor)
    if round_at < 0 then
        -- The first round runs one class per frame from the tick after a load (all at once was a 433 ms freeze
        -- right after joining, report 20261027-095623). Asked before it's done (a take/put in the first frames):
        -- the rest is looked up here at once, as it always was - no answer comes from a half-done round.
        local q = round_q or { at = os.clock(), i = 0 }
        for i = q.i + 1, #MAIN_ROOTS do
            local p = MAIN_ROOTS[i]
            if not util.valid(main_cls[p]) then
                local c = StaticFindObject(p)
                if util.valid(c) then main_cls[p] = c end
            end
        end
        round_at, round_q, round_due = q.at, nil, false
    end
    local cls
    pcall(function() cls = actor:GetClass() end)
    local a = util.addr(cls)
    if not a then return is_main_uncached(actor) end
    local name = util.fname(cls)
    local e = main_by_class[a]
    if e and e.name == name then return e.yes end
    if e then main_by_class[a], first_seen[a] = nil, nil end
    local seen = first_seen[a] or os.clock()
    first_seen[a] = seen
    local r = is_main_uncached(actor)
    if r or round_at >= seen then main_by_class[a], first_seen[a] = { name = name, yes = r }, nil
    elseif not round_q then round_due = true end
    return r
end

-- Items a container makes itself (a disassembly bench's output: W_DisassemblyWorkbenchUI calls
-- JigTryAddItemSomewhere on the bench's component) fire no added event: that function adds with AddNewItemToSlot,
-- or onto a stack with CLIENT_UpdateCount (decompiled BP_JigComponent). The host never heard of a guest's output,
-- acked the input's consume and its next list took the output away (user 2026-10-31: "the decrafted items appear
-- in the lower section, then immediately despawn"). Looked at the next frame (the hook may run before the add):
-- an item of that kind this game hasn't seen there is a put-in, a stack of it that grew is an "N".
local made = {}
local made_fn = function(self, LocalComp, ItemID)
    util.safe(function()
        if applying or not shared() then return end
        local comp = util.obj(LocalComp) or util.obj(self)
        local da
        pcall(function() da = full_path(ItemID:get()) end)
        if comp and da then made[#made + 1] = { comp = comp, da = da } end
    end, "loot.made")
end
-- Water purified in a container (tablets dropped onto a dirty bottle, canteen or jug): the game removes the dirty one
-- and the tablets the way its window clears an item with no room (uiremove), and adds the clean one with
-- AddNewItemToSlot in the dirty one's cell - no event for either (decompiled JigItemOverItemComp PurifyWater). The
-- host never heard: its next list brought the dirty one back and took the clean one (report 2026-12-28 21:22, fridge).
-- (no room in that cell: the game goes through JigTryAddItemSomewhere, which made_fn sees)
loot._PURIFY = "/Game/JigSInventory/Jigsaw/Widgets/ItemOverItem/JigItemOverItemComp.JigItemOverItemComp_C:PurifyWater"
loot._CLEAN = { DA_WaterBottle = true, DA_WaterCanteen = true, DA_WaterJug = true }
function loot._purified(self, Receiver, Dropped)
    if applying or not shared() then return end
    local slot, tablets = util.obj(Receiver), util.obj(Dropped)
    if tablets then pcall(function() uiremove.by_player(uid_str(tablets.ItemUniqueID)) end) end
    if not slot then return end
    local grid, m = nil, { water = true }
    pcall(function() uiremove.by_player(uid_str(slot.ItemUniqueID)); m.cell = slot.SlotIndex; grid = slot.ContainerMother end)
    if not util.valid(grid) then return end
    pcall(function() m.mother = uid_str(grid.ContainerID); m.comp = grid.JigMultiplayerComp end)
    if util.valid(m.comp) and m.cell and m.mother then made[#made + 1] = m end
end
-- is this item what that entry made?
function loot._is_made(m, it)
    if not m.water then return it.da == m.da and not it.parent end
    return it.cell == m.cell and it.mother == m.mother and loot._CLEAN[(it.da or ""):match("([%w_]+)$") or ""] == true
end
local function flush_made()
    if not made[1] then return end
    local list = made
    made = {}
    local looked = {}
    for _, m in ipairs(list) do
        local owner
        if util.valid(m.comp) then pcall(function() owner = m.comp:GetOwner() end) end
        local ok, id = false, nil
        if util.valid(owner) and is_main(owner) then ok, id = pcall(id_of, owner) end
        if ok and role == "host" then
            mark_dirty(id, m.comp)
        elseif ok then
            for _, it in ipairs(jig.contents_of(m.comp)) do
                if loot._is_made(m, it) and not looked[it.uid] then
                    looked[it.uid] = true
                    local was = count_seen[it.uid]
                    if not was and not rev[it.uid] and now - (put_sent[it.uid] or -10) >= 1.0 then
                        da_of[it.uid], count_seen[it.uid], put_sent[it.uid] = it.da, it.count or 1, now
                        add_q[#add_q + 1] = { uid = it.uid, id = id, comp = m.comp, da = it.da, count = it.count,
                                              dur = { X = it.dx, Y = it.dy } }
                    elseif was and (it.count or 1) > was then
                        stack_up(owner, it.uid, it.count or 1)
                    end
                end
            end
        end
    end
end

local function player_jig()
    local c
    pcall(function() c = game.player().BP_JigMultiplayer end)
    return util.valid(c) and c or nil
end
local function local_uid(theirs) return alias[theirs] or theirs end

-- An item repaired in a container (or a repair kit lying in it, used): the game writes its new condition with
-- ServerFunc_UpdateDurabilityByUID on the container - weapon, armor and attachment, dragged or by the menu (decompiled
-- JigItemOverItemComp, JigContextMenuComp) - and nothing else. The host never heard: its next list brought the old
-- condition back, the kit stayed used. The guest tells it as "D <id> <uid> <condition>,<most> <item>"; the host's own
-- goes with its list. (No action number: an older host ignores the message and would never ack it.)
loot._DUR = JIG_COMP .. ":ServerFunc_UpdateDurabilityByUID"
loot._worn = {}
function loot._on_worn(self, uid)
    if applying or not shared() then return end
    local comp = util.obj(self)
    if not comp or util.same(comp, player_jig()) then return end   -- (my own gun: every shot)
    local u
    pcall(function() u = uid_str(uid:get()) end)
    if u then loot._worn[#loot._worn + 1] = { comp = comp, uid = u } end
end
loot._worn_fn = function(self, uid) util.safe(loot._on_worn, "loot.worn", self, uid) end
-- (a frame on: the hook may run before the game has written it)
function loot._flush_worn()
    if not loot._worn[1] then return end
    local list, told = loot._worn, {}
    loot._worn = {}
    for _, m in ipairs(list) do
        local owner
        if util.valid(m.comp) then pcall(function() owner = m.comp:GetOwner() end) end
        local ok, id = false, nil
        if util.valid(owner) and is_main(owner) then ok, id = pcall(id_of, owner) end
        if ok and role == "host" then
            mark_dirty(id, m.comp)
        elseif ok and not told[m.uid] then
            told[m.uid] = true
            for _, it in ipairs(jig.contents_of(m.comp)) do
                if it.uid == m.uid and it.da then
                    local theirs = rev[it.uid] or it.uid
                    -- (its list not taken over yet: that one mustn't bring the old condition back)
                    for _, h in ipairs(host_list[id] or {}) do
                        if type(h) == "table" and h.uid == theirs then h.dx, h.dy = it.dx, it.dy end
                    end
                    channel:send(string.format("D %s %s %.3f,%.3f %s", id, theirs, it.dx or 0, it.dy or 0, it.da))
                    log.info("loot: the condition of " .. (it.da:match("[%w_]+$") or "item") .. " in " .. id .. " changed - telling the host")
                    break
                end
            end
        end
    end
end
function loot._apply_worn(payload)
    if role ~= "host" or not shared() then return end
    local id, uid, x, da = payload:match("^D (%S+) (%S+) (%-?%d+%.?%d*),%-?%d+%.?%d* (%S+)$")
    x = tonumber(x)
    if not x then return end
    local actor = find(id)
    local comp = actor and comp_of(actor)
    if not comp then
        stats.missing = stats.missing + 1
        keep_for_later("D", id, payload)
        return
    end
    local mine, hit, one, n = alias[uid] or uid, nil, nil, 0
    for _, it in ipairs(jig.contents_of(comp)) do
        if it.da == da then
            n, one = n + 1, it
            if it.uid == mine then hit = it; break end
        end
    end
    -- (no pairing: by its kind, only when there is no other of it)
    hit = hit or (n == 1 and one) or nil
    if hit then
        -- (the most stays this world's)
        local v = math.max(0, math.min(x, hit.dy or 0))
        local ok = jig.set_condition(hit, v, hit.dy or 0)
        log.info(string.format("loot: the other player changed the condition of %s in %s to %.0f%s", da:match("[%w_]+$") or "item", id, v,
            ok and "" or " - FAILED here"))
    end
    mark_dirty(id, comp)   -- (its list says what is true, whichever it was)
end

local function give_back(p)
    local id, uid, part, sure = p:match("^L (%S+) (%S+) ?(%d*) ?(%*?)$")
    sure = sure == "*"   -- (the host saw that very item leave: somebody else has it. Without, the refusal may be wrong)
    local t = id and sent_takes[id .. " " .. uid]
    if not t or now - t.at > 120 then return end
    sent_takes[id .. " " .. uid] = nil
    local pc = player_jig()
    if not pc then return end
    -- The very item (a move into the bag keeps its uid), when it lies loose. Else one like it that is just a thing: never
    -- something worn or in hand, never one with things in it (the player's own backpack went for one it had taken,
    -- with everything in it, 2026-12-29). Out of a bag, where most takes go, only when the host is sure: it stayed
    -- there, twice in the world (kit 2026-12-29).
    local best
    local items, holds = jig.contents_of(pc), {}
    for _, it in ipairs(items) do if it.parent then holds[it.parent] = true end end
    local function in_bag(it) return sure and items[it.parent] and jig.is_bag(items[it.parent].da) end
    for i, it in ipairs(items) do
        -- (filled and kept for a while: what is in it is the player's by now)
        if it.uid == t.uid and it.da == t.da and (not it.parent or in_bag(it)) and not (holds[i] and now - t.at > 10) then best = it; break end
    end
    if not best then
        local slots, merged = jig.in_slots(pc), nil
        for i, it in ipairs(items) do
            if it.da == t.da and it.uid ~= t.uid and not holds[i] and not slots[it.uid] then
                if not it.parent then
                    if not best or (it.count or 1) > (best.count or 1) then best = it end
                -- (the stack in the bag it went onto has more than it alone)
                elseif in_bag(it) and (it.count or 1) > t.n and (not merged or it.count > merged.count) then merged = it end
            end
        end
        best = best or merged
    end
    local name = (t.da:match("([%w_]+)$") or "item"):gsub("^DA_", "")
    if not best then
        log.warn("loot: the host had no " .. name .. " left in " .. id .. " - nothing here to give back (" .. (sure and "in use or gone" or "not loose") .. "): it stays")
        return
    end
    local n = math.min(tonumber(part) or t.n, t.n, best.count or 1)
    applying = true
    local ok, err = jig.take(pc, best.uid, n, best.count or 1)
    applying = false
    log.warn(string.format("loot: the host had no %s left in %s (taken there at the same moment) - gave back %d%s", name, id, n,
        ok and " (no duplicate)" or (" FAILED: " .. tostring(err))))
    if ok then require("mirror.notify").show("Someone else took that " .. name .. " at the same moment - they keep it.", "info") end
end

-- Rearranging inside a shared container: send the whole layout (uids as the other game knows them).
local function on_moved(self, ItemUID)
    if applying or not shared() then return end
    local comp = util.obj(self)
    if not comp then return end
    local owner
    pcall(function() owner = comp:GetOwner() end)
    if not (util.valid(owner) and is_main(owner)) then return end
    local uid
    pcall(function() uid = uid_str(ItemUID:get()) end)
    if not uid then return end
    moved[uid] = true
    local ok, id = pcall(id_of, owner)
    if ok and id then move_q[id] = comp end
end

local function flush_moves()
    for id, comp in pairs(move_q) do
        if still(id, comp) then
            local list = jig.contents_of(comp)
            for _, h in ipairs(list) do h.uid = rev[h.uid] or h.uid end
            channel:send(string.format("M %s %d %s", id, next_seq(id), jig.encode(list, true)))
            mark_dirty(id, comp)
            stats.moved = (stats.moved or 0) + 1
            log.info("loot: rearranged " .. id .. " - telling the other game")
        end
    end
    move_q = {}
end

local function apply_move(payload)
    if not shared() then return end
    local id, s, rest = payload:match("^M (%S+) (%d+) (.*)$")
    if not id then return end
    local actor = find(id)
    local comp = actor and comp_of(actor)
    if not comp then return end
    local n = 0
    pcall(function() n = comp.MainJigContainers:GetArrayNum() end)
    if n == 0 then acked(id, s, comp); return end
    applying = true
    local ok, mv, failed = pcall(jig.apply_layout, comp, jig.decode(rest), local_uid, player_jig())
    applying = false
    acked(id, s, comp)
    if not ok then log.warn("loot: couldn't rearrange " .. id .. ": " .. tostring(mv)); return end
    log.info(string.format("loot: the other player rearranged %s - %d moved here%s", id, mv,
        failed > 0 and (", " .. failed .. " couldn't move") or ""))
end

local function apply_add(payload)
    if not shared() then return end
    local id, uid, da, count, dx, dy, s, cell, rot, slot, holder, inside =
        payload:match("^A (%S+) (%S+) (%S+) (%-?%d+) (%S+) (%S+) (%d+) (%-?%d+):(%d):(%-?%d+):?([%w_%-]*) ?(%S*)$")
    if not id then return end
    local place = { cell = tonumber(cell) >= 0 and tonumber(cell) or nil, rot = rot == "1", slot = tonumber(slot) >= 0 and tonumber(slot) or nil,
                    holder = holder ~= "" and holder or nil }
    local actor = find(id)
    local comp = actor and comp_of(actor)
    if added_once[uid] then
        -- a repeat of a put already done: skip it while that item is still here, or when it's no newer than what
        -- was acked (a replay). A newer put of an item gone from here is the same item put back: add it again.
        -- With the container not here it is kept and decided when it shows up: dropped, a guest who took the item
        -- out of one container the host hadn't loaded (that take waits, so the item still counts as added) and put
        -- it into another lost it for good (T18: items gone from storage after long sessions).
        local here = comp and (count_of(comp, alias[uid] or uid) > 0 or count_of(comp, uid) > 0)
        if role ~= "host" or (comp and (here or (tonumber(s) or 0) <= (ack[id] or 0))) then
            if comp then acked(id, s, comp) end
            return
        end
        if comp then added_once[uid], alias[uid] = nil, nil end
    end
    if not comp then
        stats.missing = stats.missing + 1
        if keep_for_later("A", id, payload) then return end
        log.info("loot: the other player put something into " .. id .. " - not here")
        return
    end
    if count_of(comp, uid) > 0 or (alias[uid] and count_of(comp, alias[uid]) > 0) then added_once[uid] = true; acked(id, s, comp); return end
    local asset = util.find(da)
    if not asset then
        log.info("loot: the other player put " .. (da:match("[^%.]+$") or da) .. " into " .. id .. " - not loaded here")
        refuse(id, uid, da, s)
        return
    end
    local slots = 0
    pcall(function() slots = comp.MainJigContainers:GetArrayNum() end)
    if role ~= "host" then list_add(id, uid, da, count, dx, dy, inside, place) end
    -- (nothing rolled here yet, or cleared by a refill while the guest had it open: without grids there is no room)
    if role == "host" and slots == 0 then pcall(jig.generate, comp) end
    if role ~= "host" and slots == 0 then
        added_once[uid] = true
        log.info(string.format("loot: the other player put %s into %s - not opened here yet, it'll be there when opened",
            da:match("[^%.]+$") or da, id))
        return
    end
    -- put into an item's compartment (an ammo tin in the crate): that item's grids here; not found (not paired yet,
    -- gone here) it goes into the container itself, kept on both games, and the host's list puts it right
    local conts, into = nil, nil
    if place.holder then
        local hu = local_uid(place.holder)
        conts = {}
        for _, c in ipairs(jig.containers_in(comp, hu)) do
            if place.slot == nil or c.slot == place.slot then conts[#conts + 1] = c end
        end
        if #conts > 0 then into = hu else
            conts = nil
            log.info("loot: the other player put " .. (da:match("[^%.]+$") or da) .. " into an item in " .. id
                .. " that isn't here - put into the container itself")
        end
    end
    applying = true
    local mine, err = jig.add_item(comp, da, tonumber(count) or 1, tonumber(dx) or 0, tonumber(dy) or 0, conts, place)
    applying = false
    if not mine then
        log.warn("loot: couldn't add the other player's " .. (da:match("[^%.]+$") or da) .. " to " .. id .. ": " .. tostring(err))
        refuse(id, uid, da, s)
        return
    end
    acked(id, s, comp)
    added_once[uid] = true
    loot._refused[id .. " " .. uid] = nil
    pair_up(id, mine, uid)
    da_of[mine], count_seen[mine] = da, tonumber(count) or 1
    stats.added = stats.added + 1
    local n, miss = 0, 0
    if inside ~= "" then
        applying = true
        local ok, a, m = pcall(jig.fill, comp, mine, jig.decode(inside))
        applying = false
        if ok then n, miss = a, m else log.warn("loot: couldn't fill the other player's item: " .. tostring(a)) end
    end
    log.info(string.format("loot: the other player put %s x%s into %s%s - added here%s", da:match("[^%.]+$") or da, count, id,
        into and (" (in " .. (da_of[into] and da_of[into]:match("[^%.]+$") or "an item") .. ")") or "",
        (n + miss > 0) and string.format(" (holding %d, %d missing)", n, miss) or ""))
end

-- "N id uid n seq da": the other player stacked n more onto that item in a shared container
local function apply_count(payload)
    if not shared() then return end
    local id, uid, n, s, da = payload:match("^N (%S+) (%S+) (%d+) (%d+) ?(%S*)$")
    n = tonumber(n)
    if not (id and n and n > 0) then return end
    local list = host_list[id]
    if list and not synced[id] then
        for _, w in ipairs(list) do if w.uid == uid then w.count = (w.count or 1) + n end end
    end
    local actor = find(id)
    local comp = actor and comp_of(actor)
    if not comp then
        stats.missing = stats.missing + 1
        keep_for_later("N", id, payload)
        return
    end
    local mine = alias[uid] or uid
    local have = count_of(comp, mine)
    if have == 0 and da ~= "" then
        local best
        for _, it in ipairs(jig.contents_of(comp)) do
            if it.da == da and not it.parent and (not best or (it.count or 1) > (best.count or 1)) then best = it end
        end
        if best then mine, have = best.uid, best.count or 1 end
    end
    if have == 0 then
        -- not opened here yet (the stack comes with the container's list) or the stack is gone here: add it
        local slots = 0
        pcall(function() slots = comp.MainJigContainers:GetArrayNum() end)
        if slots == 0 or da == "" then acked(id, s, comp); return end
        applying = true
        local made, err = jig.add_item(comp, da, n, 0, 0)
        applying = false
        if not made then
            log.warn("loot: couldn't add the other player's stacked " .. (da:match("[%w_]+$") or da) .. " to " .. id .. ": " .. tostring(err))
            refuse(id, uid, da, s)
            return
        end
        acked(id, s, comp)
        log.info(string.format("loot: the other player stacked %d %s in %s - not here, added as a new stack", n, da:match("[%w_]+$") or "item", id))
        return
    end
    applying = true
    local ok, err = pcall(function() comp:ServerUpdateCountByUID(jig.guid(mine), have + n) end)
    applying = false
    if ok then jig.show_count(comp, mine, have + n); count_seen[mine] = have + n end
    acked(id, s, comp)
    stats.added = stats.added + 1
    log.info(string.format("loot: the other player stacked %d more onto a stack in %s - %d now%s", n, id, have + n,
        ok and "" or (" FAILED: " .. tostring(err))))
end

-- Guest: loot this game rolled itself is never shown. Every game runs its own refill timer for every container and rolls
-- new loot at the next open; the host's world has none of it, so a take of it was refused and pulled out of the bag
-- again (player reports 2026-12-26 and 2026-12-27: 9 and 10 items at once after the host sat in its pause menu for
-- 105 s; the same in two games 2026-12-29). Put away inside the open, before the window reads the items; the host's
-- list fills it. Only in the containers the game rolls, and only what nobody put there: not the host's (paired or seen
-- in its list), not the player's own (seen when put in), nor what is still being told (crafted, filled, refused).
loot._rolls_cls, loot._waiting = {}, {}
function loot._rolls(owner)
    local cls
    pcall(function() cls = owner:GetClass() end)
    local a, name = util.addr(cls), util.fname(cls)
    local e = a and loot._rolls_cls[a]
    if e and e.name == name then return e.yes end
    local yes = false
    for _, p in ipairs(PREFETCH) do
        local c = main_cls[p]
        if util.valid(c) then pcall(function() yes = owner:IsA(c) == true end) end
        if yes then break end
    end
    if a then loot._rolls_cls[a] = { name = name, yes = yes } end
    return yes
end
function loot._hide_own(id, comp, owner)
    if held[id] or made[1] or fills[1] or not loot._rolls(owner) then return end
    local n = 0
    applying = true
    for _, it in ipairs(jig.contents_of(comp)) do
        local u = it.uid
        if u and not it.parent and not rev[u] and not count_seen[u] and not put_sent[u] and not loot._add_skip[u] then
            local ok, done = pcall(jig.take, comp, u, it.count or 1, it.count or 1)
            if ok and done then n = n + 1 end
        end
    end
    applying = false
    if n == 0 then return end
    loot._waiting[id] = true
    log.info(string.format("loot: %s - %d item(s) of this game's own refill put away until the host's list is here", id, n))
end
-- its window is open right now
function loot._on_screen(comp)
    local up = false
    pcall(function() up = util.valid(comp.InventoryWidgetRef) and comp.InventoryWidgetRef:IsVisible() == true end)
    return up
end

-- quiet = applied inside the open itself (same frame, before the UI shows it): no redraw needed
local function sync_from_host(id, quiet)
    local comp, list = opened[id], host_list[id]
    if not (comp and list) then return end
    if not still(id, comp) then opened[id] = nil; return end
    if held[id] then return end
    local first = not synced[id]
    synced[id] = true
    -- (a window that waited longer than that for the list, the host in its menu: redrawn only while it is still open)
    local redraw = now - (opened_at[id] or -100) < 5.0 or (loot._waiting[id] and loot._on_screen(comp))
    loot._waiting[id] = nil
    -- items this game never told the host about (no put sent, not from a host list): the list below removes them
    local unknown = {}
    if not first then
        for _, it in ipairs(jig.contents_of(comp)) do
            if not rev[it.uid] and not count_seen[it.uid] then unknown[it.uid] = { da = it.da, holder = it.holder } end
        end
    end
    applying = true
    local ok, set, added, removed, missing, pairs_ = pcall(jig.apply_contents, comp, list)
    applying = false
    if not ok then log.warn("loot: couldn't take over the host's contents of " .. id .. ": " .. tostring(set)); return end
    if next(unknown) then
        local here = {}
        for _, it in ipairs(jig.contents_of(comp)) do here[it.uid] = true end
        for uid, u in pairs(unknown) do
            -- (gone together with the bag it was in: the bag was told, with what is in it)
            if not here[uid] and (not u.holder or here[u.holder]) then
                log.warn(string.format("loot: %s - the host's list removed %s that was never sent to it (%s%s)", id,
                    (u.da or "?"):match("[%w_]+$") or "?", u.holder and "inside another item; " or "",
                    loot._add_skip[uid] or "no add event seen for it"))
            end
        end
    end
    note_items(comp)
    for _, p in ipairs(pairs_) do
        if p.want.uid then pair_up(id, p.uid, p.want.uid) end
    end
    applying = true
    local lok, mv = pcall(jig.apply_layout, comp, list, local_uid, player_jig())
    applying = false
    if lok and mv > 0 then log.info(string.format("loot: %s rearranged to the host's layout (%d moved)", id, mv)) end
    stats.synced = (stats.synced or 0) + 1
    if not first then
        local again = reopened[id]
        reopened[id] = nil
        if added + removed > 0 then
            -- still open on screen after a reopen: redraw it with the host's items
            if again and not quiet and redraw then
                pcall(function() game.player():RequestServerData(comp, {}) end)
            end
            stats.fixed = (stats.fixed or 0) + 1
            log.info(string.format("loot: %s corrected to the host's contents (%d added, %d removed%s)", id, added, removed,
                missing > 0 and (", " .. missing .. " not loaded here") or ""))
        end
        return
    end
    if added + removed > 0 and not quiet and redraw then
        -- open on screen: redraw it with the host's items (no message - it should just look right)
        local owner
        pcall(function() owner = comp:GetOwner() end)
        if util.valid(owner) then pcall(function() game.player():RequestServerData(comp, {}) end) end
    end
    recheck[id] = now + 1.0
    log.info(string.format("loot: %s now holds the host's items (%d: %d kept, %d added, %d removed%s)", id, #list, set, added,
        removed, missing > 0 and (", " .. missing .. " missing - opened before the host's list came, or not loaded here") or ""))
end

local function on_generated(comp, via)
    if not shared() or not util.valid(comp) then return end
    local owner
    pcall(function() owner = comp:GetOwner() end)
    local main = util.valid(owner) and is_main(owner)
    if diag_left > 0 then
        diag_left = diag_left - 1
        log.info(string.format("loot: open seen (%s): %s, shared container %s", via, util.class_name(owner) or "?", tostring(main)))
    end
    if not main then return end
    local ok, id = pcall(id_of, owner)
    if not ok then return end
    -- A fresh host list (asked while the player came near): take it over right here, inside the open, so the
    -- container never shows this game's copy first. "init" runs before the UI reads it; "request" just after, same frame.
    local fresh = role ~= "host" and host_list[id] and now - (list_at[id] or -100) < FRESH
        and (pending[id] or 0) <= (host_ack[id] or 0)
    local was_empty = role ~= "host" and jig.is_empty(comp)
    -- (opened again within 2 s: left as it is below, whatever list is here)
    if role ~= "host" and (not fresh or (opened[id] and now - (opened_at[id] or -100) < 2.0)) then
        util.safe(loot._hide_own, "loot.hide_own", id, comp, owner)
        applying = false
    end
    note_items(comp)
    if role == "host" then
        -- Every generation, not just the first: some containers (shops) roll new stock after a while.
        pushed[id] = true
        push_q[id] = { comp = comp, at = now + 0.3 }
    elseif opened[id] then
        -- Opened again: the host's copy may have changed since (things the game adds or fills on its own,
        -- like a gas pump's cans, fire no event here). Ask again; its answer corrects this copy.
        if now - (opened_at[id] or -100) < 2.0 then return end
        opened[id], opened_at[id] = comp, now
        reopened[id] = true
        if fresh then reopened[id] = via ~= "init" or nil; sync_from_host(id, via == "init")
        else asked_at[id] = now; channel:send("Q " .. id) end
    elseif fresh then
        opened[id], opened_at[id] = comp, now
        sync_from_host(id, via == "init")
    else
        opened[id], opened_at[id] = comp, now
        if not host_list[id] and not jig.is_empty(comp) then
            -- the host's list isn't here yet: show nothing rather than this game's own roll, its items come in a moment
            applying = true
            pcall(jig.apply_contents, comp, {})
            applying = false
            loot._waiting[id] = true
        end
        -- (nothing was in it before this open: not one emptied by hiding this game's own roll)
        if host_list[id] and was_empty then
            local n, miss = jig.set_starting(comp, host_list[id])
            log.info("loot: " .. id .. " preset to the host's items (" .. tostring(n) .. " set"
                .. (n and miss > 0 and (", " .. miss .. " not loaded here") or (n and "" or (" FAILED: " .. tostring(miss)))) .. ")")
        end
        if host_list[id] then apply_q[id] = now + 0.3
        elseif not asked[id] then asked[id] = true; channel:send("Q " .. id) end
    end
end

local function flush_pushes()
    for id, q in pairs(push_q) do
        if now >= q.at then
            push_q[id] = nil
            if still(id, q.comp) then
                cchan:send("C " .. id .. " " .. (ack[id] or 0) .. " " .. jig.encode(jig.contents_of(q.comp), true))
                stats.pushed = (stats.pushed or 0) + 1
            end
        end
    end
end

local LIST_EVERY, SCAN_EVERY, AHEAD_M, AHEAD_STEP = 120.0, 2.0, 35, 0.15
local ahead, ahead_scan_in, ahead_step_in = {}, 0.0, 0.0
-- The container list is rebuilt LIST_SLICE components per frame (it was one 120-160 ms frame every
-- LIST_EVERY s); the old list stays in use until the new one is done. Components come from a
-- tracked list (one walk per world, new ones via BeginPlay) instead of a FindAllOf each time.
-- Host: one list for the copies of all guests (loot.init); each made its own, all in the same frames after a join.
local listing = { known = {}, left = 0.0 }
local JIG = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C"
local LIST_SLICE = 150
local function list_containers()
    -- (the container classes are still being looked up, one per frame: listing now would force them all at once)
    if round_at < 0 then listing.left = 0.1; return end
    local comps, walked = util.instances("BP_JigComponent_C", JIG)
    if not walked then listing.left = 1.0; return end
    listing.build = { comps = comps, i = 1, out = {} }
end
local function list_step()
    local g, me, build = ghost.get(), game.player(), listing.build
    local comps, out = build.comps, build.out
    local last = math.min(#comps, build.i + LIST_SLICE - 1)
    for i = build.i, last do
        local comp = comps[i]
        local owner
        if util.valid(comp) then pcall(function() owner = comp:GetOwner() end) end
        if util.valid(owner) and not util.same(owner, g) and not util.same(owner, me) and is_main(owner) then
            local ok, id = pcall(id_of, owner)
            local l
            pcall(function() l = util.vec(owner:K2_GetActorLocation()) end)
            if ok and l then out[#out + 1] = { id = id, comp = comp, loc = l } end
        end
    end
    build.i = last + 1
    if build.i > #comps then listing.known, listing.build, listing.done = out, nil, os.clock() end
end
local function ahead_scan()
    ahead = {}
    local gl = ghost.location()
    if not gl then return end
    for _, k in ipairs(listing.known) do
        if not pushed[k.id] then
            local d = util.dist(gl, k.loc)
            if d < AHEAD_M * 100 then ahead[#ahead + 1] = { id = k.id, comp = k.comp, d = d } end
        end
    end
    table.sort(ahead, function(a, b) return a.d > b.d end)
end
local function list_tick(dt)
    -- (one copy keeps the list; the next takes over once that one's guest is gone)
    local t = os.clock()
    if listing.by ~= loot and t - (listing.at or -100) < 1.0 then return end
    listing.by, listing.at = loot, t
    listing.left = listing.left - dt
    if listing.build then util.safe(list_step, "loot.list")
    elseif listing.left <= 0 then listing.left = role == "host" and LIST_EVERY or 15.0; util.safe(list_containers, "loot.list") end
end
-- Guest: containers within NEAR_M are asked about every 2 s, so their host list is already here (fresh)
-- when one is opened - the open then shows the host's items at once instead of correcting itself a moment later.
local NEAR_M, NEAR_EVERY, near_in = 3.0, 1.0, 0.0
local function near_ask()
    local l
    pcall(function() l = util.vec(game.player():K2_GetActorLocation()) end)
    if not l then return end
    for _, k in ipairs(listing.known) do
        local id = k.id
        if util.dist(l, k.loc) < NEAR_M * 100 and now - (asked_at[id] or -100) >= 2.0
                and not (host_list[id] and now - (list_at[id] or -100) < 2.0) then
            asked[id], asked_at[id] = true, now
            channel:send("Q " .. id)
        end
    end
end
local function ahead_tick(dt)
    list_tick(dt)
    ahead_scan_in = ahead_scan_in - dt
    if ahead_scan_in <= 0 then ahead_scan_in = SCAN_EVERY; util.safe(ahead_scan, "loot.ahead_scan") end
    ahead_step_in = ahead_step_in - dt
    if ahead_step_in > 0 or #ahead == 0 then return end
    ahead_step_in = AHEAD_STEP
    local e = table.remove(ahead)
    if pushed[e.id] or not still(e.id, e.comp) then return end
    jig.generate(e.comp)
    pushed[e.id] = true
    push_q[e.id] = { comp = e.comp, at = now + 0.3 }
    stats.ahead = (stats.ahead or 0) + 1
end

function loot.guest_arriving()
    pushed, push_q, ahead, ahead_scan_in = {}, {}, {}, 0.0
    -- (several joining at once: a list made a moment ago does for them all)
    listing.left = math.min(listing.left, os.clock() - (listing.done or -100) < 10 and 10.0 or 0.0)
    alias, rev, added_once, put_sent, ack = {}, {}, {}, {}, {}
    paired_in, left_from, loot._refused = {}, {}, {}
    emptied, emptied_n = {}, 0
    log.info("loot: a guest is arriving - container contents will be sent again ahead of time")
end

-- host: which containers a guest asked for that aren't loaded here (the guest sees them empty until they are) -
-- only a counter before, so a report couldn't say which (audit N11); one line per 10 s at most
local miss_ids, miss_log_at = {}, -100
local function note_miss(id)
    stats.missing = stats.missing + 1
    miss_ids[#miss_ids + 1] = id
    if now - miss_log_at < 10 then return end
    miss_log_at = now
    log.info(string.format("loot: %d container(s) a guest opened aren't loaded in this world (they stay empty there until I come near): %s",
        #miss_ids, table.concat(miss_ids, ", ", 1, math.min(#miss_ids, 8))))
    miss_ids = {}
end

local function answer(id)
    local actor = find(id)
    local comp = actor and comp_of(actor)
    if not comp then note_miss(id); return end
    jig.generate(comp)
    pushed[id] = true
    push_q[id] = { comp = comp, at = now + 0.3 }
end

local function prefetch(actor)
    if role == "host" or not shared() or not util.valid(actor) then return end
    local ok, id = pcall(id_of, actor)
    if not ok then return end
    -- every interaction asks again (the host's copy can change without events), at most every 2 s
    if now - (asked_at[id] or -100) < 2.0 or (host_list[id] and now - (list_at[id] or -100) < FRESH) then return end
    asked[id], asked_at[id] = true, now
    channel:send("Q " .. id)
end
local prefetch_fn = function(self) util.safe(function() prefetch(self:get()) end, "loot.prefetch") end
local generate_fn = function(self) util.safe(function() on_generated(self:get(), "init") end, "loot.generated") end
local request_fn = function(self, JigMpCompRef)
    util.safe(function() on_generated(JigMpCompRef:get(), "request") end, "loot.request")
end
local hook_fn = function(self, ItemUID) util.safe(on_removed, "loot.removed", self, ItemUID) end
-- Using an item straight out of a container (rip clothing, eat, drink, read, open a loot box...) consumes it:
-- the game fires only JigMP_OnItemConsumed, no removed event. The host kept the item and its next list put
-- it back on the guest's copy - every rip left the rags AND the clothes (report 20261027-171134). Sent the
-- next frame like a stack (the pre-hook may run before the count changes).
local consumed_fn = function(self, ConsumedItem)
    util.safe(function()
        if applying or not shared() then return end
        local actor, uid = self:get(), nil
        pcall(function() uid = uid_str(ConsumedItem:get()[UID]) end)
        if uid and util.valid(actor) then eaten[#eaten + 1] = { actor = actor, uid = uid } end
    end, "loot.consumed")
end
-- A player's rip/eat/read never reaches the container's JigMP_OnItemConsumed: SERVER_RequestConsumeItem runs
-- TargetComp.HandleLocalRequestConsumeItem(uid, n, <the asking player's comp>, ..), which fires the event on that
-- comp's owner - the player (decompiled BP_JigComponent; live: a guest's rips in a bin came back 6x, report
-- 20261027-205518). The function itself runs on the container's component: hooked there (self = container comp).
local consume_req_fn = function(self, ItemUID)
    util.safe(function()
        if applying or not shared() then return end
        local comp, owner, uid = util.obj(self), nil, nil
        if not comp then return end
        pcall(function() owner = comp:GetOwner() end)
        pcall(function() uid = uid_str(ItemUID:get()) end)
        if uid and util.valid(owner) then eaten[#eaten + 1] = { actor = owner, uid = uid } end
    end, "loot.consume_request")
end
local function flush_eaten()
    if not eaten[1] then return end
    local list = eaten
    eaten = {}
    for _, e in ipairs(list) do
        -- (the UI's no-room removal: nobody took it - the host's list puts it back here)
        if not uiremove.is(e.uid) and util.valid(e.actor) and is_main(e.actor) then removed(e.actor, e.uid) end
    end
end
-- Dropping an item out of a container (all of it or part of a stack) fires no "removed" event on the
-- container: the drop request on its component is the only sign.
local drop_fn = function(self, ItemUID)
    util.safe(function()
        local comp = util.obj(self)
        if not comp then return end
        local owner
        pcall(function() owner = comp:GetOwner() end)
        if not (util.valid(owner) and is_main(owner)) then return end
        on_removed({ get = function() return owner end }, ItemUID)
    end, "loot.dropped")
end
local main_removed_fn = function(self, FromContainerUID, ItemUID) util.safe(on_removed, "loot.main_removed", self, ItemUID) end
local main_added_fn = function(self, ToContainerUID, ItemUID, ToContainerName, ItemInfo)
    util.safe(on_added, "loot.added", self, ItemUID, ItemInfo)
end
local item_added_fn = function(self, ItemUID) util.safe(on_added, "loot.item_added", self, ItemUID, nil) end
local move_fn = function(self, ItemUID) util.safe(on_moved, "loot.moved", self, ItemUID) end
local stack_fn = function(self, FromCom, ToComp, DroppedUID, ReceiverUID)
    util.safe(on_stack, "loot.stack", FromCom, ToComp, DroppedUID, ReceiverUID)
end
local split_fn = function(self, FromComp, ToComp, ItemUID)
    util.safe(on_split, "loot.split", FromComp, ToComp, ItemUID)
end
loot._purify_fn = function(self, Receiver, Dropped) util.safe(loot._purified, "loot.purified", self, Receiver, Dropped) end
local fill_fn = function(self, FromComp, ToComp, ItemUID, ToContainerUID)
    util.safe(on_fill, "loot.fill", FromComp, ToComp, ItemUID, ToContainerUID)
end

-- Once per world, a few seconds in: weapons made without their stats by older versions get them.
local repair_in = 8.0
local JIG_CLASS
local function repair_player_stats()
    local p = game.player()
    if not util.valid(p) then repair_in = 5.0; return end
    local comp
    pcall(function() comp = p.BP_JigComponent end)
    if not util.valid(comp) then
        JIG_CLASS = util.valid(JIG_CLASS) and JIG_CLASS or StaticFindObject(JIG_COMP)
        pcall(function() comp = p:GetComponentByClass(JIG_CLASS) end)
    end
    if not util.valid(comp) then log.info("loot: stat repair skipped - no inventory component"); return end
    local n, names = jig.repair_stats(comp)
    if n > 0 then log.info("loot: gave " .. n .. " item(s) their missing stats: " .. table.concat(names, ", ")) end
    local twins = jig.twin_grids(comp)
    if twins > 0 then
        local moved, detached, left = jig.merge_twins(comp, comp)
        log.warn(string.format("loot: %d bag compartment(s) in the inventory existed twice (old versions) - merged: %d item(s) moved"
            .. " into the shown one, %d twin(s) removed%s", twins, moved, detached,
            left > 0 and (", " .. left .. " item(s) had no room and stay hidden in a twin") or ""))
    end
end

local function spot_of(x)
    if x.spot == nil then
        local a, b, c = x.id:match("@(%-?%d+),(%-?%d+),(%-?%d+)$")
        x.spot = a and { X = tonumber(a) * 10, Y = tonumber(b) * 10, Z = tonumber(c) * 10 } or false
    end
    return x.spot or nil
end
local function main_copy()
    local ok, m = pcall(function() return require("mirror.peers").main("mirror.loot") end)
    return not ok or m == nil or m == loot
end
-- one kept change (old: from an earlier game); true when it's done with: applied, handed back or moot
local function retry_one(x, at, dt, old)
    local spot = spot_of(x)
    local d = at and spot and util.dist(at, spot)
    if d and d > LOAD_R then return false end   -- that far its container isn't loaded here: no lookup
    local actor = find(x.id)
    if actor and comp_of(actor) then
        log.info("loot: the container for a kept " .. (loot._KIND[x.k] or "change") .. (old and " from an earlier game" or "")
            .. " is here now (" .. x.id .. ") - applying it")
        orphan = old and {} or nil
        local o = orphan
        if x.k == "A" then util.safe(apply_add, "loot.kept_add", x.p) elseif x.k == "N" then util.safe(apply_count, "loot.kept_count", x.p)
        elseif x.k == "D" then util.safe(loot._apply_worn, "loot.kept_worn", x.p)
        else util.safe(apply, "loot.kept_take", x.p) end
        orphan = nil
        if o and o.failed then x.gone = true; return false end   -- (no room / not loaded: tried again next game)
        return true
    end
    if d and d < NEAR_R then x.near = (x.near or 0) + dt end
    if (x.near or 0) >= NEAR_S then
        -- the host stood at its place and the container isn't there: it isn't in this world
        if old then
            x.gone = true
            log.warn("loot: a kept change from an earlier game is for " .. x.id .. ", not in this world - kept on disk, tried again next game")
            return false
        end
        if x.k == "A" then
            log.warn("loot: a kept put-in is for " .. x.id .. ", not in this world - the other player keeps the item")
            refund_put(x.p)
        else
            log.warn("loot: a kept " .. (loot._KIND[x.k] or "change") .. " is for " .. x.id .. ", not in this world - dropped")
        end
        return true
    end
    if x.k == "A" and not lasting(x) and now - x.t > LATER_S then
        -- memory-only (a car trunk): a session's end loses it, so it's handed back after LATER_S as before
        log.warn(string.format("loot: gave up on a kept put-in for %s after %d s - that container never showed up here", x.id, LATER_S))
        refund_put(x.p)
        return true
    end
    return false
end

local function retry_later(dt)
    local w = world_key()
    if w then load_kept() end
    local at
    pcall(function() at = util.vec(game.player():K2_GetActorLocation()) end)
    local list, changed = later, false
    later = {}
    for _, x in ipairs(list) do
        if (x.w and x.w ~= w) or not retry_one(x, at, dt, false) then
            local dup = false
            for _, y in ipairs(later) do if y.p == x.p then dup = true end end
            if not dup then later[#later + 1] = x end
        else
            changed = true
        end
    end
    local k = kept
    if w and k and k.left[1] and main_copy() then
        -- in order per container: one still waiting holds the ones after it (a take run past a put-in that failed
        -- removed another item of that kind, and the put-in done next game was a copy)
        local left, stuck = {}, {}
        for _, x in ipairs(k.left) do
            if x.w ~= w or x.gone or stuck[x.id] or not retry_one(x, at, dt, true) then
                if x.w == w then stuck[x.id] = true end
                left[#left + 1] = x
            else
                changed = true
            end
        end
        k.left = left
    end
    if changed then save_kept() end
end
-- (host: kept changes to retry, or an earlier game's not read yet)
local function kept_due()
    if later[1] then return true end
    if not (kept and kept.loaded) then return world_key() ~= nil end
    return kept.left[1] ~= nil
end

function loot.tick(dt)
    if repair_in then
        repair_in = repair_in - dt
        if repair_in <= 0 then repair_in = nil; util.safe(repair_player_stats, "loot.repair_stats") end
    end
    if role == "off" then return end
    now = now + dt
    if role == "host" then
        later_in = later_in - dt
        if later_in <= 0 then
            later_in = 1.0
            if kept_due() then crumb.at("loot: kept"); util.safe(retry_later, "loot.later", 1.0) end
        end
    end
    crumb.at("loot: ui")
    util.safe(jig.flush_ui, "jig.ui")
    hook_in = hook_in - dt
    if hook_in <= 0 then
        hook_in = 1.0
        -- (give_back ignores a take older than 120 s: kept, every take of the session piled up here)
        for k, t in pairs(sent_takes) do if now - t.at > 120 then sent_takes[k] = nil end end
        crumb.at("loot: hooks")
        -- Blueprint hooks take one callback here (UE4SS 3.0.1 never runs a second, "post" one). It runs after the game's
        -- function (measured 2026-12-29 on BP_LootContainer OnExecuteInteract: the flag it flips was already flipped).
        util.ensure_hook(GENERATE, generate_fn)
        util.ensure_hook(REQUEST, request_fn)
        for _, c in ipairs(PREFETCH) do
            util.ensure_hook(c .. ":OnBeginInteract", prefetch_fn)
            util.ensure_hook(c .. ":OnExecuteInteract", prefetch_fn)
        end
        util.ensure_hook(JIG_COMP .. ":HandleServerDropRequest", drop_fn)
        util.ensure_hook(JIG_COMP .. ":HandleSameContainerMoveToIndex", move_fn)
        util.ensure_hook(JIG_COMP .. ":SERVER_RequestStackItem", stack_fn)
        util.ensure_hook(JIG_COMP .. ":SERVER_RequestSplitItem", split_fn)
        util.ensure_hook(JIG_COMP .. ":ServerFunc_HandleMoveToCapacityContainer", fill_fn)
        util.ensure_hook(JIG_COMP .. ":JigTryAddItemSomewhere", made_fn)
        util.ensure_hook(loot._PURIFY, loot._purify_fn)
        util.ensure_hook(loot._DUR, loot._worn_fn)
        uiremove.ensure_hook()
        util.ensure_hook(JIG_COMP .. ":HandleLocalRequestConsumeItem", consume_req_fn)
        for _, c in ipairs(MAIN) do
            util.ensure_hook(c .. ":JigMP_OnItemRemoved", hook_fn)
            util.ensure_hook(c .. ":JigMP_OnItemConsumed", consumed_fn)
            util.ensure_hook(c .. ":JigMP_OnItemAdded", item_added_fn)
            util.ensure_hook(c .. ":JigMP_OnMainContainerItemRemoved", main_removed_fn)
            util.ensure_hook(c .. ":JigMP_OnMainContainerItemAdded", main_added_fn)
        end
        if not shared() then
            alias, rev, added_once, put_sent, put_into, add_q, moved, move_q = {}, {}, {}, {}, {}, {}, {}, {}
            paired_in, left_from, loot._refused, loot._back, loot._put_seq = {}, {}, {}, {}, {}
            pushed, push_q, host_list, opened, asked, synced, apply_q = {}, {}, {}, {}, {}, {}, {}
            pending, held, ack, main_by_class, first_seen = {}, {}, {}, {}, {}
            host_ack, recheck, reopened, list_at, asked_at, da_of = {}, {}, {}, {}, {}, {}
            loot._waiting, loot._rolls_cls = {}, {}
        end
    end
    crumb.at("loot: moves/adds")
    if round_at < 0 and not round_q and shared() then round_due = true end
    if round_due or round_q then util.safe(main_round_tick, "loot.main_classes") end
    util.safe(flush_stacks, "loot.stacks")
    util.safe(flush_fills, "loot.fills")
    util.safe(flush_eaten, "loot.consumed")
    util.safe(let_go, "loot.let_go")
    util.safe(flush_moves, "loot.moves")
    util.safe(flush_made, "loot.made")
    util.safe(loot._flush_worn, "loot.worn")
    util.safe(flush_adds, "loot.adds")
    if role == "host" then
        crumb.at("loot: push")
        util.safe(flush_pushes, "loot.push")
        crumb.at("loot: ahead")
        if ghost.get() then util.safe(ahead_tick, "loot.ahead", dt) end
    else
        util.safe(loot._back_step, "loot.back")
        crumb.at("loot: near")
        list_tick(dt)
        near_in = near_in - dt
        if near_in <= 0 then near_in = NEAR_EVERY; util.safe(near_ask, "loot.near") end
        crumb.at("loot: sync")
        -- only while the host's list already has all of this player's takes/puts (never undoes one)
        for id, at in pairs(recheck) do
            if now >= at then
                recheck[id] = nil
                if (pending[id] or 0) <= (host_ack[id] or 0) then util.safe(sync_from_host, "loot.recheck", id) end
            end
        end
        for id, at in pairs(apply_q) do
            if now >= at then
                apply_q[id] = nil
                -- taken from since that list came (host lagging / gone a while): the list still holds it and would
                -- bring it back. Ask again - the answer comes after the take and has it.
                if (pending[id] or 0) <= (host_ack[id] or 0) then util.safe(sync_from_host, "loot.sync", id)
                else asked_at[id] = now; channel:send("Q " .. id) end
            end
        end
    end
    local function take_contents(p)
        if role == "host" or not shared() then return end
        local id, a, rest = p:match("^C (%S+) (%d+) ?(.*)$")
        if not id then return end
        host_list[id], host_ack[id], list_at[id] = jig.decode(rest), tonumber(a), now
        if (pending[id] or 0) <= tonumber(a) then util.safe(sync_from_host, "loot.sync", id) end
    end
    crumb.at("loot: messages")
    cchan:pump(take_contents)
    channel:pump(function(p)
        local k = p:sub(1, 2)
        if is_trade(p) then traded() end
        if k == "A " then util.safe(apply_add, "loot.apply_add", p)
        elseif k == "M " then util.safe(apply_move, "loot.apply_move", p)
        elseif k == "N " then util.safe(apply_count, "loot.apply_count", p)
        elseif k == "D " then util.safe(loot._apply_worn, "loot.apply_worn", p)
        elseif k == "C " then take_contents(p)
        elseif k == "R " then
            if role ~= "host" and shared() then
                local id, uid, da, s = p:match("^R (%S+) (%S+) (%S+) ?(%d*)$")
                if id then
                    -- the host never acks a refused action: was it my last one here, it no longer waits for one (the
                    -- host's lists stayed un-taken-over until some other action of mine there was acked)
                    if tonumber(s) and (pending[id] or 0) <= tonumber(s) then pending[id] = nil end
                    -- (taken out and put in again since: this answers the earlier put, the later one has its own)
                    if tonumber(s) and tonumber(s) < (loot._put_seq[uid] or 0) then return end
                    stats.rejected = (stats.rejected or 0) + 1
                    local name = (da:match("([%w_]+)$") or da):gsub("^DA_", "")
                    log.warn("loot: the host had no room for your " .. name .. " in " .. id .. " - it is only in your copy")
                    util.safe(loot._hand_back, "loot.hand_back", id, uid, name)
                end
            end
        elseif k == "L " then
            if role ~= "host" and shared() then util.safe(give_back, "loot.give_back", p) end
        elseif k == "Q " then
            if role == "host" then
                local id = p:match("^Q (%S+)$")
                if id then util.safe(answer, "loot.answer", id) end
            end
        else util.safe(apply, "loot.apply", p) end
    end)
end

function loot.is_shared(actor) return is_main(actor) end
function loot.prefetch(actor) util.safe(prefetch, "loot.prefetch", actor) end

function loot.status()
    return string.format("loot: taken sent %d, applied %d | put in sent %d, added %d | contents sent %d (ahead %d), taken over %d, corrected %d, no room %d%s",
        stats.sent, stats.applied, stats.put, stats.added, stats.pushed or 0, stats.ahead or 0, stats.synced or 0,
        stats.fixed or 0, stats.rejected or 0, stats.missing > 0 and (", container not found " .. stats.missing) or "")
end


-- Respawn/reload: the old world's objects are freed - drop them without touching them.
local function forget_world()
    main_cls, main_by_class, first_seen, da_of = {}, {}, {}, {}
    listing.known, listing.build, listing.done = {}, nil, nil
    round_at, round_q, round_due = -1, nil, false
    repair_in = 8.0
    loot._drop_waiting()
    opened, left_from = {}, {}
end
-- What the hooks noted for the next frame (objects of the world as it was).
function loot._drop_waiting()
    eaten, stacks, fills, made, add_q, moved, move_q, push_q, loot._worn = {}, {}, {}, {}, {}, {}, {}, {}, {}
end
function loot._waiting_n() return #eaten + #stacks + #fills + #made + #add_q + #loot._worn end
-- This copy stops (its guest left, or co-op ended): its hooks stay registered, and what they noted was all worked off
-- in one frame when the slot was used again, maybe worlds later. The next start sends the containers anew.
function loot.stop()
    loot._on = false
    loot._drop_waiting()
    pushed, ahead, ahead_scan_in = {}, {}, 0.0
end
-- (tests: how many entries the per-item tables hold - a long session must not pile them up)
function loot._sizes()
    local out = {}
    for name, t in pairs({ alias = alias, rev = rev, paired_in = paired_in, added_once = added_once, da_of = da_of, count_seen = count_seen,
                           put_sent = put_sent, put_into = put_into, sent_takes = sent_takes, emptied = emptied, later = later }) do
        local n = 0
        for _ in pairs(t) do n = n + 1 end
        out[name] = n
    end
    return out
end

function loot.init(c, r, s)
    game.on_world_reset(forget_world)
    cfg, role, session = c, r, s
    loot._on = true
    if role == "host" then
        local ok, p = pcall(require, "mirror.peers")
        if ok and type(p) == "table" and p.shared then listing = p.shared("loot_list", listing) end
    end
    if cfg.loot_sync == false then role = "off" end
    log.info("loot: " .. (role == "off" and "off" or "container contents are shared (taken + put in)"))
end

return loot
