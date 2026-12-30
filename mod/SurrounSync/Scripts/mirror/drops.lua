-- Items dropped on the ground show up for the other player, and picking one up removes it there.

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local events = require("mirror.events")
local jig = require("mirror.jig")
local names = require("mirror.names")

local drops = {}

local PLAYER = "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C"
local JIG = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C"
local KSL = "/Script/Engine.Default__KismetSystemLibrary"
local F = require("mirror.fields")
local INFO, ITEM_ID, COUNT, DURABILITY, UID = F.INFO, F.ITEM_ID, F.COUNT, F.DURABILITY, F.UID
local PICKUP_REF, ROTATED, ITEM_VEC, WEIGHT, PRICE = F.PICKUP_REF, F.ROTATED, F.ITEM_VEC, F.WEIGHT, F.PRICE
local PENDING, IS_CONTAINER, MOTHER, SLOT_INDEX, IN_INDEX = F.PENDING, F.IS_CONTAINER, F.MOTHER, F.SLOT_INDEX, F.IN_INDEX

local cfg, role, session
local channel = events.reliable("drops")
local peers = require("mirror.peers")
-- More than two players (host): a dropped item lies once in the host's world, held by the copy of this module
-- of whoever dropped it. A "T" (picked up) that this copy sends goes to the other guests as well.
channel.send = function(self, p)
    local r = events.send(self, p)
    if p:sub(1, 2) == "T " and not peers.relaying() then
        peers.relay("mirror.drops", drops, function(m) m.relay_take(p) end)
    end
    return r
end
local tracked = {}
local seen = {}
local copies = {}
local alias = {}
local finish = {}
local contents = {}
local finished = {}
-- A loose magazine's pickup class has no container settings, so its copy here has no grid for the rounds
-- (the game builds the mag's capacity container only when it goes into an inventory). unfilled[uid] = the
-- item list the copy couldn't hold; when it's picked up here the list goes into the new inventory item.
local unfilled = {}
local refill = {}
-- The game's own pickup of a mag copy ran none of the pickup hooks (2026-10-24 in-game): it was only seen
-- as "gone" from the ground. held[uid] = the inventory items of the copy's kind while it lies near the
-- player, so the new one can be told apart when it goes.
local held = {}
local now = 0.0
local check_in = 0.0
local stats = { sent = 0, made = 0, removed = 0, forced = 0 }

local full_path, uid_str, guid = jig.full_path, jig.uid_str, jig.guid

local ended = {}
local PICKUP_COMP = "/Game/JigSInventory/Jigsaw/Pickup/BP_JigPickupComponent.BP_JigPickupComponent_C"
local BEACON = "/Game/Blueprints/HordeSystem/Beacon/Buildable_HordeBeacon.Buildable_HordeBeacon_C"

local function alive(a)
    if not util.valid(a) then return false end
    if util.marked(ended, a) then return false end
    local ksl = util.cdo(KSL)
    if not ksl then return true end
    local ok, r = pcall(function() return ksl:IsValid(a) end)
    if not ok or r ~= true then return false end
    local dying = false
    pcall(function() dying = a:IsActorBeingDestroyed() == true end)
    return not dying
end

local function on_ground(a)
    if not alive(a) then return false, "gone" end
    local parent, hidden
    pcall(function() parent = a:GetAttachParentActor() end)
    if util.valid(parent) then return false, "attached to " .. (util.class_name(parent) or "?") end
    pcall(function() hidden = a.bHidden == true end)
    if hidden then return false, "hidden" end
    return true
end

local function tracked_uid(actor)
    if not util.valid(actor) then return nil end
    for uid, a in pairs(tracked) do
        if util.same(a, actor) then return uid end
    end
    return nil
end

local world_stats = { sent = 0, removed = 0, missing = 0 }

local resend, sent_list
local function forget(uid)
    local a = tracked[uid]
    if a then ended[util.addr(a) or 0] = nil end
    tracked[uid], copies[uid], seen[uid], resend[uid], sent_list[uid], held[uid] = nil, nil, nil, nil, nil, nil
    unfilled[uid] = nil
end

local function jig_of(actor)
    local cls = util.find(JIG)
    if not cls then return nil end
    local c
    pcall(function() c = actor:GetComponentByClass(cls) end)
    return util.valid(c) and c or nil
end

local function item_of(actor)
    local da
    pcall(function()
        local c = actor:GetComponentByClass(util.find(PICKUP_COMP))
        da = full_path(c.ItemDataAsset)
    end)
    if not da then
        pcall(function() da = full_path(jig_of(actor).PickupInfo[INFO][ITEM_ID]) end)
    end
    return da
end

local contents_of = jig.contents_of
-- Both players picked up the same item before hearing of the other's pickup (the game picks up at once, here):
-- both kept it. Now one keeps it - the host, else the lower player slot - and the other game takes its copy back
-- out of the inventory. A pickup message carries the picker's slot (a relayed one would look like the host's).
local mine, mine_w = {}, {}       -- drop uid / world items -> { item = inventory uid, da = asset, at = now }
local RACE_S = 15
local lost_race, caught_pickup
local function drop_da(uid)
    local c = copies[uid]
    if c and c.da then return c.da end
    local a = tracked[uid]
    local da
    if a then pcall(function() da = item_of(a) end) end
    return da
end
local function send_take(uid, item, da)
    mine[uid] = { item = item, da = da or drop_da(uid), at = now }
    channel:send("T " .. uid .. " " .. peers.my_slot())
end
local function describe(list)
    local out = {}
    for _, h in ipairs(list) do
        out[#out + 1] = string.format("%s x%d%s @%s", (h.da or "?"):match("[^%.]+$") or "?", h.count or 1,
            h.parent and (" in " .. h.parent) or "", tostring(h.slot))
    end
    return table.concat(out, ", ")
end
-- What the copy holds after the other game's list went on is the parts check's baseline: a fresh copy
-- spawns with the item's default parts and the check could look before the list lands - that landing
-- isn't a change made here (in-game the guest sent the host's own parts back).
local function apply_contents(uid, comp, want, what)
    local set, added, removed, missing = jig.apply_contents(comp, want)
    local now_in = contents_of(comp)
    log.info(string.format("drops: %s contents - %d set, %d added, %d extra removed, %d missing (of %d) - now [%s]", what,
        set, added, removed, missing, #want, describe(now_in)))
    pcall(function() sent_list[uid] = jig.encode(now_in) end)
    return set + added, missing
end

-- the copy of uid (actor) holds nothing of its list: keep the list for the pickup, show the round count on the ground
local function note_unfilled(uid, actor, placed, missing)
    if not (placed == 0 and missing > 0) then unfilled[uid] = nil; return end
    local list = contents[uid]
    if unfilled[uid] == list then return end
    unfilled[uid] = list
    local n = 0
    for _, w in ipairs(list) do if not w.parent then n = n + (w.count or 1) end end
    pcall(function() actor:GetComponentByClass(util.find(PICKUP_COMP)).RepCapacity = n end)
    log.info(string.format("drops: the copy has no container for its %d item(s) (%d inside) - they go into it when it's picked up here",
        #list, n))
end

local function shared() return role == "host" or (session and session.in_world()) end
local function traded() if session and session.checkpoint and shared() then session.checkpoint("drops") end end
-- (on top of the relay send above: replacing it left a 3-4 player host's pickup unsent to the other guests, whose
-- copy of the item stayed for them to pick up again - T10 audit 2026-10-31)
local relay_send = channel.send
channel.send = function(self, p) if p:find("^[DT] ") then traded() end return relay_send(self, p) end

-- " <name>" when the item has a custom name (names.lua), else ""
local function name_field(uid)
    local n = uid and names.get(uid)
    return n and (" " .. names.encode(n)) or ""
end

local function send_drop(pickup, own_uid)
    if util.valid(pickup) then util.safe(require("mirror.itemclean").mark, "drops.clean_mark", pickup) end
    if not shared() or not util.valid(pickup) then return end
    if tracked_uid(pickup) then return end
    local comp = jig_of(pickup)
    if not comp then log.warn("drops: dropped pickup has no Jig component"); return end
    local da, count, dur, uid
    local vec, weight, price = { X = 0, Y = 0 }, 0, 0
    pcall(function()
        local info = comp.PickupInfo
        da = full_path(info[INFO][ITEM_ID])
        count = info[INFO][COUNT]
        local d = info[INFO][DURABILITY]
        dur = { X = d.X, Y = d.Y }
        uid = uid_str(info[UID])
    end)
    pcall(function()
        local info = comp.PickupInfo[INFO]
        local v = info[ITEM_VEC]
        vec = { X = v.X, Y = v.Y }
        weight, price = info[WEIGHT] or 0, info[PRICE] or 0
    end)
    if own_uid and (not uid or uid == "0_0_0_0") then uid = own_uid end
    if not da then da = item_of(pickup) end
    if not (da and uid) then log.warn("drops: couldn't read the dropped item's info"); return end
    if tracked[uid] and alive(tracked[uid]) then return end
    local l, r
    pcall(function() l = pickup:K2_GetActorLocation(); r = pickup:K2_GetActorRotation() end)
    if not l then return end
    tracked[uid] = pickup
    channel:send(string.format("D %s %s %d %.3f %.3f %.1f %.1f %.1f %.1f %.1f %.1f %.0f %.0f %.4f %.2f", uid, da,
        count or 1, dur and dur.X or 0, dur and dur.Y or 0, l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll,
        vec.X or 0, vec.Y or 0, weight, price) .. name_field(uid))
    local inside, line, n = contents_of(comp), {}, 0
    for i, h in ipairs(inside) do
        local par = h.parent and line[h.parent]
        if h.da and (par or not h.parent) then
            n = n + 1
            line[i] = n
            channel:send(string.format("I %s %s %d %.3f %.3f %d %d", uid, h.da, h.count, h.dx, h.dy, par or 0, h.slot or 0)
                .. name_field(h.uid))
        end
    end
    stats.sent = stats.sent + 1
    log.info(string.format("drops: dropped %s x%d%s - sent", da:match("[^%.]+$") or da, count or 1,
        #inside > 0 and (" (holding " .. describe(inside) .. ")") or ""))
end

-- Dropping takes the item out with RemoveGetInfo, which gives it (and all it holds) new UIDs: a custom name
-- goes over to the new ones before the drop is sent.
local function carry_name(item_uid, pickup)
    local old, new, comp
    pcall(function() local g = item_uid:get(); old = uid_str(g) end)
    if not old or old == "0_0_0_0" or not util.valid(pickup) then return end
    comp = jig_of(pickup)
    pcall(function() new = uid_str(comp.PickupInfo[UID]) end)
    if new and new ~= old then names.moved(old, new, comp) end
end

local function on_dropped(self, ItemUID, FromContainerUID, ActorRef)
    if not util.same(self:get(), game.player()) then return end
    local pickup = util.obj(ActorRef)
    carry_name(ItemUID, pickup)
    send_drop(pickup)
end

-- Drops from a container or of part of a stack never reach the player's OnItemDropped: the game tells the
-- container instead, or nobody. Every drop path fills the spawned pickup with SetPickupContainerData and then
-- returns from the drop request, so pickups filled during a drop request are this player's drops.
-- "In this frame" by the game's frames too: a guest's copy stopped when they left hears these hooks but has no tick, its
-- own clock stands, and every pickup made in the world since counted as this frame's (2026-12-29).
local function this_moment(e) return e.at == now and e.f == util.frame() end
local function noted(list, actor)
    if list[1] and not this_moment(list[1]) then list = {} end
    list[#list + 1] = { actor = actor, at = now, f = util.frame() }
    return list
end
local filled = {}
local function on_filled(self)
    local comp = util.obj(self)
    if not comp then return end
    local owner
    pcall(function() owner = comp:GetOwner() end)
    if util.valid(owner) then filled = noted(filled, owner) end
end
local function on_drop_request(item_uid)
    local list = filled
    filled = {}
    for _, f in ipairs(list) do
        if this_moment(f) then
            if item_uid then carry_name(item_uid, f.actor) end
            send_drop(f.actor)
        end
    end
end

-- The horde beacon's final-wave rewards (SpawnRewards) are plain pickups spawned with no owner, so no drop
-- path sees them. Their components begin play inside SpawnRewards: pickups begun in the same frame as the
-- SpawnRewards hook are the rewards. They're sent like drops a moment later (count set, info filled); world
-- pickups can carry a zero UID, so a reward without one gets a made-up one.
local begun, rewards = {}, {}
local function on_pickup_begin(self)
    local comp = util.obj(self)
    if not comp then return end
    local owner
    pcall(function() owner = comp:GetOwner() end)
    if util.valid(owner) then begun = noted(begun, owner) end
end
local function on_rewards()
    if not shared() then return end
    local n = 0
    for _, b in ipairs(begun) do
        if this_moment(b) then
            n = n + 1
            rewards[#rewards + 1] = { actor = b.actor, at = now + 0.5 }
        end
    end
    begun = {}
    log.info(string.format("drops: horde beacon rewards spawned here (%d) - sending them", n))
end
local function send_rewards()
    local keep = {}
    for _, r in ipairs(rewards) do
        if now < r.at then keep[#keep + 1] = r
        elseif on_ground(r.actor) then
            send_drop(r.actor, string.format("%d_%d_%d_%d", math.random(1, 2147483646), math.random(1, 2147483646),
                math.random(1, 2147483646), math.random(1, 2147483646)))
        end
    end
    rewards = keep
end

local function make(payload)
    local uid, da, count, dx, dy, x, y, z, pi, ya, ro, vx, vy, wt, pr =
        payload:match("^D (%S+) (%S+) (%-?%d+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)")
    local dname = payload:match("^D" .. string.rep(" %S+", 15) .. " (%S+)$")
    if uid and dname then names.set(uid, names.decode(dname), true) end
    if not uid then return end
    if not shared() then return end
    if tracked[uid] and alive(tracked[uid]) then return end
    local asset = util.find(da)
    if not asset then
        log.info("drops: the other player dropped " .. (da:match("[^%.]+$") or da) .. " - not loaded here, not shown")
        return
    end
    local cls
    pcall(function() cls = asset.PickupClass end)
    if not util.valid(cls) then log.warn("drops: " .. da .. " has no PickupClass"); return end
    local world = game.world()
    local pickup
    log.info("drops: spawning the other player's drop " .. (da:match("[^%.]+$") or da))
    local ok, err = pcall(function()
        pickup = world:SpawnActor(cls, { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) },
            { Pitch = tonumber(pi), Yaw = tonumber(ya), Roll = tonumber(ro) })
    end)
    if not (ok and util.valid(pickup)) then log.warn("drops: spawn failed: " .. tostring(err)); return end
    local is_container = false
    pcall(function() is_container = asset["IsContainer?"] == true end)
    local comp = jig_of(pickup)
    if is_container then
        finish[#finish + 1] = { actor = pickup, uid = uid, count = tonumber(count) or 1, dx = tonumber(dx) or 0,
                                dy = tonumber(dy) or 0, at = now + 0.5 }
    elseif comp then
        local size = { X = tonumber(vx) or 0, Y = tonumber(vy) or 0 }
        local weight, price = tonumber(wt), tonumber(pr)
        if size.X <= 0 or size.Y <= 0 then
            pcall(function() local v = asset.SlotDimensions; size = { X = v.X, Y = v.Y } end)
        end
        if not weight then pcall(function() weight = asset.Weight end) end
        if not price then pcall(function() price = asset.Price end) end
        local okw, errw = pcall(function()
            local info = comp.PickupInfo
            info[INFO][ITEM_ID] = asset
            info[INFO][COUNT] = tonumber(count) or 1
            info[INFO][DURABILITY] = { X = tonumber(dx) or 0, Y = tonumber(dy) or 0 }
            info[INFO][ITEM_VEC] = size
            info[INFO][WEIGHT] = weight or 0
            info[INFO][PRICE] = price or 0
            info[INFO][PENDING] = -1.0
            info[UID] = guid(uid)
            info[IS_CONTAINER] = false
            info[MOTHER] = { A = 0, B = 0, C = 0, D = 0 }
            info[SLOT_INDEX] = 0
            info[IN_INDEX] = 0
            info[PICKUP_REF] = pickup
            info[ROTATED] = false
        end)
        if not okw then log.warn("drops: couldn't write the item info: " .. tostring(errw)) end
        local ns, errs = nil, nil
        pcall(function() ns, errs = jig.write_stats(comp.PickupInfo[INFO], asset) end)
        if ns == nil then log.warn("drops: couldn't give the copy its stats (it may do nothing when used): " .. tostring(errs)) end
        pcall(function()
            local i = comp.PickupInfo[INFO]
            local v = i[ITEM_VEC]
            log.info(string.format("drops: copy info - size %sx%s, weight %s, pending %s, count %s",
                tostring(v.X), tostring(v.Y), tostring(i[WEIGHT]), tostring(i[PENDING]), tostring(i[COUNT])))
        end)
    end
    tracked[uid] = pickup
    copies[uid] = { da = da }
    stats.made = stats.made + 1
end

local function take_content(payload)
    local uid, da, count, dx, dy, rest = payload:match("^I (%S+) (%S+) (%-?%d+) (%S+) (%S+) ?(.*)$")
    if not uid then return end
    local par, slot, nm = (rest or ""):match("^(%d+) (%-?%d+) ?(%S*)$")
    local list = contents[uid] or {}
    list[#list + 1] = { da = da, count = tonumber(count) or 1, dx = tonumber(dx) or 0, dy = tonumber(dy) or 0,
                        parent = par ~= "0" and tonumber(par) or nil, slot = tonumber(slot),
                        name = nm and nm ~= "" and names.decode(nm) or nil }
    contents[uid] = list
    local a = finished[uid]
    if a and alive(a) then
        local comp = jig_of(a)
        if comp then note_unfilled(uid, a, apply_contents(uid, comp, list, da:match("[^%.]+$") or da)) end
    end
end

-- An attachment put on (or taken off) a weapon lying on the ground is a comp-to-comp move into (out of) the
-- pickup's own Jig component: nothing is dropped or picked up, so the other game's copy kept the old parts.
-- After such a move the dropped item's whole contents go over again ("C <uid> <base> <list>").
-- Both players changing parts at once each sent a whole list, and each list put back the part the other had just
-- taken off: a duplicate (T10 item-sync audit 2026-10-31). A list now carries the one both games last agreed on
-- (sent_list: "-" empty, "*" unknown), and the other game applies only what changed from it on top of its own parts.
resend, sent_list = {}, {}
local function wire(line) if line == nil then return "*" end return line == "" and "-" or line end
local applying = false
local function on_comp_move(From, To)
    if applying or not shared() then return end
    for _, c in ipairs({ From, To }) do
        local owner
        pcall(function() owner = c:GetOwner() end)
        local uid = tracked_uid(owner)
        if uid then resend[uid] = now + 0.3 end
    end
end
local function send_contents()
    for uid, at in pairs(resend) do
        if now >= at then
            resend[uid] = nil
            local a = tracked[uid]
            local comp = alive(a) and jig_of(a)
            if comp then
                local inside = contents_of(comp)
                local line = jig.encode(inside)
                if line ~= sent_list[uid] then
                    local base = sent_list[uid]
                    sent_list[uid] = line
                    channel:send("C " .. uid .. " " .. wire(base) .. " " .. wire(line))
                    log.info(string.format("drops: a dropped item's parts changed here - now [%s], sent", describe(inside)))
                end
            end
        end
    end
end
-- The move hook above never fired in a real game (no "parts changed" in any log), so dropped items near
-- the player are also compared with their last known parts list every check (0.5 s). The first look
-- only records the list; a later difference goes over like a hooked move.
local PARTS_NEAR_CM = 400
local function poll_parts(uid, a, pl)
    local l
    pcall(function() l = util.vec(a:K2_GetActorLocation()) end)
    if not (l and util.dist(l, pl) <= PARTS_NEAR_CM) then return end
    local comp = jig_of(a)
    if not comp then return end
    local line = jig.encode(contents_of(comp))
    if sent_list[uid] == nil then sent_list[uid] = line
    elseif line ~= sent_list[uid] and not resend[uid] then resend[uid] = now end
end
-- An item's place in a parts list: its holder's place, its kind and slot, and which one of those it is there.
local function places(list)
    local key, at, n = {}, {}, {}
    for i, h in ipairs(list) do
        local k = (h.parent and key[h.parent] or "") .. "/" .. tostring(h.da) .. "#" .. tostring(h.slot)
        n[k] = (n[k] or 0) + 1
        k = k .. "~" .. n[k]
        key[i], at[k] = k, h
    end
    return key, at
end
local function part(h, parent)
    return { da = h.da, count = h.count, dx = h.dx, dy = h.dy, slot = h.slot, cell = h.cell, rot = h.rot,
             name = h.name, parent = parent }
end
local function moved_num(a, b) return math.abs((a or 0) - (b or 0)) > 0.001 end
-- mine, with what changed from base to theirs: their removals, additions and count/durability changes
local function merged_parts(base, theirs, mine)
    local _, was = places(base)
    local tkey, now_ = places(theirs)
    local mkey = places(mine)
    local out, idx, out_at = {}, {}, {}
    for i, h in ipairs(mine) do
        local k = mkey[i]
        local holder = h.parent and idx[h.parent]
        if (not h.parent or holder) and not (was[k] and not now_[k]) then
            local w = part(h, holder)
            local b, t = was[k], now_[k]
            if b and t then
                w.count = (w.count or 1) + (t.count or 1) - (b.count or 1)
                if moved_num(t.dx, b.dx) or moved_num(t.dy, b.dy) then w.dx, w.dy = t.dx, t.dy end
            end
            if w.count > 0 then out[#out + 1] = w; idx[i] = #out; out_at[k] = #out end
        end
    end
    for i, h in ipairs(theirs) do
        local k = tkey[i]
        local holder = h.parent and out_at[tkey[h.parent] or ""]
        if not was[k] and not out_at[k] and (not h.parent or holder) then
            out[#out + 1] = part(h, holder)
            out_at[k] = #out
        end
    end
    return out
end
local function same_parts(a, b)
    if #a ~= #b then return false end
    local _, at = places(b)
    for k, h in pairs(select(2, places(a))) do
        local o = at[k]
        if not o or (o.count or 1) ~= (h.count or 1) or moved_num(o.dx, h.dx) or moved_num(o.dy, h.dy) then return false end
    end
    return true
end
local function take_changed(payload)
    local uid, base, line = payload:match("^C (%S+) (%S+) (%S+)$")
    if not uid then return end
    local function list_of(s) return jig.decode(s == "-" and "" or s) end
    local theirs = list_of(line)
    local a = finished[uid] or tracked[uid]
    local comp = alive(a) and jig_of(a)
    if not comp then contents[uid], sent_list[uid] = theirs, nil; return end
    local list, here = theirs, jig.encode(contents_of(comp))
    -- a change of mine not sent yet (the 0.5 s check hasn't seen it): theirs lacks it for good
    local unsent = sent_list[uid] ~= nil and here ~= sent_list[uid]
    if base ~= "*" then list = merged_parts(list_of(base), theirs, jig.decode(here)) end
    contents[uid] = list
    applying = true
    local ok, placed, missing = pcall(apply_contents, uid, comp, list, "changed parts")
    applying = false
    if ok then note_unfilled(uid, a, placed, missing) end
    -- that change goes over on top of their list. One already sent isn't sent again: they merge it from my own
    -- list, and both games answering a same-moment change applied each count change twice (Sentinel R5: a 30 -> 12
    -- mag beside a scope taken off there lost the mag on both sides).
    if unsent and base ~= "*" and not same_parts(list, theirs) then
        channel:send("C " .. uid .. " " .. line .. " " .. wire(jig.encode(list)))
        log.info(string.format("drops: parts changed on both sides at once - now [%s], sent", describe(list)))
    end
end

local SAME_CM = 15
local function remove_world(payload)
    if not shared() then return end
    local cls, x, y, z, da, from = payload:match("^W (%S+) (%S+) (%S+) (%S+) (%S+) ?(%d*)$")
    if not cls then return end
    local at = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
    local best, best_d = nil, 60
    local function pick(list)
        for _, o in ipairs(list) do
            if on_ground(o) and not tracked_uid(o) then
                local l
                pcall(function() l = util.vec(o:K2_GetActorLocation()) end)
                local d = l and util.dist(l, at)
                if d and d < best_d and item_of(o) == da then best, best_d = o, d end
            end
        end
    end
    -- a pile picked up fast was one full object walk per item: a shared 2 s list, walked again only on a miss
    -- (an item dropped since the list was made)
    local list, age = util.all_of(cls, 2.0)
    pick(list)
    if not best and age > 0 then pick(util.all_of(cls, 0)) end
    -- the same item I picked up (a race) only when my pickup lay within SAME_CM of theirs, or nothing of the kind still
    -- lies here: in a pile, their pickup of the can next to mine took my can back out of my bag and removed theirs here
    -- too, and a real race removed the neighbour - an item lost each time (T10 audit 2026-10-31). Both games decide
    -- from what both know (the two pickups' distance is the same number on each side; a pile's leftovers lie in
    -- both), never from which lying item is nearest here: with cans closer together than the two worlds' drift, that
    -- split - one game a race, the other a neighbour - and made a can more than there was (Sentinel R4). Either
    -- answer, taken on both sides, keeps the count.
    local race_i, race_d
    for i, m in ipairs(mine_w) do
        local d = m.da == da and now - m.at <= RACE_S and util.dist(m.loc, at)
        if d and d < 60 and (not race_d or d < race_d) then race_i, race_d = i, d end
    end
    if race_i and (not best or race_d < SAME_CM) then
        local m = table.remove(mine_w, race_i)
        if lost_race then lost_race(m, tonumber(from)) end
        log.info("drops: the other player picked up the " .. (da:match("[^%.]+$") or da) .. " I picked up at the same moment")
        return
    end
    if best then
        pcall(function() best:K2_DestroyActor() end)
        util.mark(ended, best)
        world_stats.removed = world_stats.removed + 1
        log.info(string.format("drops: the other player picked up %s - removed here (%.0f cm off)",
            da:match("[^%.]+$") or da, best_d))
    else
        world_stats.missing = world_stats.missing + 1
        log.info("drops: the other player picked up " .. (da:match("[^%.]+$") or da) .. " - not lying here")
    end
end

local function remove(payload)
    local uid, from = payload:match("^T (%S+) ?(%d*)$")
    local m = uid and mine[uid]
    if m then
        mine[uid] = nil
        if now - m.at <= RACE_S and lost_race then lost_race(m, tonumber(from)) end
    end
    local a = uid and tracked[uid]
    if a and not m and caught_pickup then caught_pickup(uid, a, tonumber(from)) end
    if a and on_ground(a) then
        pcall(function() a:K2_DestroyActor() end)
        stats.removed = stats.removed + 1
        log.info("drops: the other player picked up a dropped item - removed here")
    end
    if uid then forget(uid) end
end

-- A join or rejoin (T10 audit 2026-10-31): the join save holds the dropped items as plain saved pickups, and a guest
-- at home forgets which of its pickups were drops. Its pickup of one then went out as a world item the host skipped
-- (its copy is tracked), the host's by a uid the guest didn't know: both kept the item. The host sends its tracked
-- drops as the join save starts (drops.join_started); the guest pairs each with the saved pickup lying there.
local PAIR_CM = 60
local to_pair = {}
local function pair_all()
    local q = to_pair
    to_pair = {}
    if not shared() then return end
    local by_cls, want = {}, 0
    for _, p in ipairs(q) do
        local uid, cls, x, y, z, da = p:match("^P (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
        if uid and not (tracked[uid] and alive(tracked[uid])) then
            by_cls[cls] = by_cls[cls] or {}
            table.insert(by_cls[cls], { uid = uid, da = da, at = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } })
            want = want + 1
        end
    end
    if want == 0 then return end
    local taken = {}
    for _, a in pairs(tracked) do local k = util.addr(a); if k then taken[k] = true end end
    -- every pickup near a wanted spot, nearest first: a pile of the same item pairs one to one
    local cands = {}
    for cls, list in pairs(by_cls) do
        for _, o in ipairs(util.all_of(cls, 0)) do
            local l
            pcall(function() l = util.vec(o:K2_GetActorLocation()) end)
            if l then
                local da
                for _, w in ipairs(list) do
                    local d = util.dist(l, w.at)
                    if d < PAIR_CM then
                        da = da or item_of(o) or false
                        if da == w.da then cands[#cands + 1] = { w = w, o = o, d = d } end
                    end
                end
            end
        end
    end
    table.sort(cands, function(a, b) return a.d < b.d end)
    local n = 0
    for _, c in ipairs(cands) do
        local k = util.addr(c.o)
        if not c.w.got and k and not taken[k] and on_ground(c.o) then
            c.w.got, taken[k] = true, true
            tracked[c.w.uid], copies[c.w.uid] = c.o, { da = c.w.da }
            n = n + 1
        end
    end
    log.info(string.format("drops: the host's %d dropped item(s) - %d found here as saved pickups", want, n))
end

local function finish_copies()
    local keep = {}
    for _, f in ipairs(finish) do
        if now < f.at then
            keep[#keep + 1] = f
        elseif alive(f.actor) then
            local comp = jig_of(f.actor)
            local ok, err = comp ~= nil, "no Jig component (gone)"
            if comp then ok, err = pcall(function()
                local info = comp.PickupInfo
                alias[uid_str(info[UID])] = f.uid
                info[INFO][COUNT] = f.count
                info[INFO][DURABILITY] = { X = f.dx, Y = f.dy }
            end) end
            if not ok then log.warn("drops: couldn't finish a container copy: " .. tostring(err)) end
            finished[f.uid] = f.actor
            if comp then note_unfilled(f.uid, f.actor, apply_contents(f.uid, comp, contents[f.uid] or {}, "copy")) end
        end
    end
    finish = keep
end

local picking = nil
function drops.tracks(actor) return tracked_uid(actor) ~= nil end
local function other_tracks(actor)
    local hit = false
    peers.each("mirror.drops", function(m) if m ~= drops and not hit and m.tracks(actor) then hit = true end end)
    return hit
end

-- A copy with unfilled contents was picked up here (uid = its drop uid, item = the new inventory item's uid if known).
local function queue_refill(uid, item, before)
    local list = uid and unfilled[uid]
    if not list then return end
    unfilled[uid] = nil
    refill[#refill + 1] = { uid = uid, item = item, da = copies[uid] and copies[uid].da, list = list, before = before,
                            at = now + 0.3 }
end
local function inventory() local c; pcall(function() c = game.player().BP_JigMultiplayer end); return util.valid(c) and c or nil end
lost_race = function(m, from)
    if not from or from >= peers.my_slot() then return end   -- (I'm the host / the lower slot: I keep it)
    local pc = inventory()
    if not pc then return end
    local list = contents_of(pc)
    local target
    if m.item then for _, it in ipairs(list) do if it.uid == m.item then target = it; break end end end
    if not target and m.da then for _, it in ipairs(list) do if it.da == m.da then target = it end end end
    local name = ((m.da or "item"):match("([%w_]+)$") or "item"):gsub("^DA_", "")
    if not target then
        log.warn("drops: picked up " .. name .. " at the same moment as another player, who keeps it - couldn't find it here to give it back")
        return
    end
    local ok, err = jig.take(pc, target.uid, target.count or 1, target.count or 1)
    if ok then
        log.warn("drops: picked up " .. name .. " at the same moment as another player, who keeps it - taken back out here (no duplicate)")
        require("mirror.notify").show("Someone else picked up that " .. name .. " at the same moment - they keep it.", "info")
    else
        log.warn("drops: picked up " .. name .. " at the same moment as another player - couldn't take it back out (" .. tostring(err) .. ")")
    end
end
-- A loose mag's pickup here is only seen at the next ground check (0.5 s): the other game's "T" for the same mag in
-- between found nothing of mine, the copy was forgotten and my check never told it - both kept the mag (T10 audit
-- 2026-10-31). A mag of its kind that wasn't in the bag while the copy lay near (held) is my pickup: tell it, and the
-- slot rule settles it on both sides as for any same-moment pickup.
caught_pickup = function(uid, a, from)
    local before = held[uid]
    if not before or on_ground(a) then return end
    local pc = inventory()
    if not pc then return end
    local da = drop_da(uid)
    local new
    for _, h in ipairs(contents_of(pc)) do
        if h.da == da and not before[h.uid] then new = h; break end
    end
    if not new then return end
    channel:send("T " .. uid .. " " .. peers.my_slot())
    if not from or from >= peers.my_slot() then queue_refill(uid, new.uid, before) end
    lost_race({ item = new.uid, da = da, at = now }, from)
end
local function do_refill(r)
    local pc = inventory()
    if not pc then return end
    local all, target = contents_of(pc), nil
    local holds = {}
    for _, h in ipairs(all) do if h.parent then holds[h.parent] = true end end
    for i, h in ipairs(all) do
        if h.da == r.da and not holds[i] then
            if h.uid == r.item then target = h; break end
            if not (r.before and r.before[h.uid]) then target = h end
        end
    end
    if not target then log.warn("drops: picked-up copy not found in the inventory - its contents couldn't be put back"); return end
    local fl = { { da = r.da } }
    for _, w in ipairs(r.list) do
        fl[#fl + 1] = { da = w.da, count = w.count, dx = w.dx, dy = w.dy, slot = w.slot, name = w.name,
                        parent = w.parent and (w.parent + 1) or 1 }
    end
    local added, missing = jig.fill(pc, target.uid, fl)
    log.info(string.format("drops: put the picked-up copy's contents into it - %d added, %d missing", added, missing))
end
local NEAR_CM = 600
local function note_held()
    local pc, pl = inventory(), nil
    pcall(function() pl = util.vec(game.player():K2_GetActorLocation()) end)
    if not (pc and pl) then return end
    local all
    for uid in pairs(unfilled) do
        local a, l = tracked[uid], nil
        pcall(function() l = util.vec(a:K2_GetActorLocation()) end)
        local da = copies[uid] and copies[uid].da
        if da and l and util.dist(l, pl) < NEAR_CM then
            all = all or contents_of(pc)
            local set = {}
            for _, h in ipairs(all) do if h.da == da then set[h.uid] = true end end
            held[uid] = set
        else
            held[uid] = nil
        end
    end
end
local function run_refills()
    local keep = {}
    for _, r in ipairs(refill) do
        if now < r.at then keep[#keep + 1] = r else util.safe(do_refill, "drops.refill", r) end
    end
    refill = keep
end
local function send_world(actor, cls, l, da, item)
    if not (cls and l and da) then return end
    mine_w[#mine_w + 1] = { loc = l, da = da, item = item, at = now }
    channel:send(string.format("W %s %.1f %.1f %.1f %s %d", cls, l.X, l.Y, l.Z, da, peers.my_slot()))
    world_stats.sent = world_stats.sent + 1
    log.info("drops: picked up a world item (" .. (da:match("[^%.]+$") or da) .. ") - telling the other game")
end

local function world_info(actor)
    if not util.valid(actor) then return nil end
    local cls, l, da = util.class_name(actor), nil, item_of(actor)
    pcall(function() l = util.vec(actor:K2_GetActorLocation()) end)
    if not (cls and l and da) then return nil end
    return { cls = cls, loc = l, da = da }
end

local function on_add_actor_pre(ActorRef)
    local actor
    pcall(function() actor = ActorRef:get() end)
    local uid = tracked_uid(actor)
    -- another guest's drop (more than two players): the copy that holds it tells everyone
    if not uid and shared() and actor and other_tracks(actor) then picking = nil; return end
    if uid then
        picking = { uid = uid, at = now }
        if unfilled[uid] then
            picking.before = {}
            local pc = inventory()
            for _, h in ipairs(pc and contents_of(pc) or {}) do picking.before[h.uid] = true end
        end
    elseif shared() then picking = { world = world_info(actor), at = now }
    else picking = nil end
end

local function on_add_actor_post()
    local p = picking
    picking = nil
    if not p then return end
    if not p.added then return end
    if not p.uid then
        if p.world then send_world(nil, p.world.cls, p.world.loc, p.world.da, p.item) end
        return
    end
    local uid, a = p.uid, tracked[p.uid]
    if a and on_ground(a) then
        pcall(function() a:K2_DestroyActor() end)
        stats.forced = stats.forced + 1
        log.warn("drops: picked-up item still looked present (no EndPlay seen) - destroyed it")
    end
    log.info("drops: a dropped item was picked up here (" .. (copies[uid] and "copy" or "own drop")
        .. ", removed by the game) - telling the other game")
    local da = drop_da(uid)
    queue_refill(uid, p.item, p.before)
    forget(uid)
    send_take(uid, p.item, da)
end

local function on_picked(self, Info, ItemUID)
    if not util.same(self:get(), game.player()) then return end
    local u, da
    pcall(function() u = uid_str(ItemUID:get()) end)
    if picking then picking.added = true; picking.item = u; return end
    pcall(function() da = full_path(Info:get()[ITEM_ID]) end)
    local key = u and (alias[u] or u)
    if not (key and copies[key]) and da then
        local pl
        pcall(function() pl = util.vec(game.player():K2_GetActorLocation()) end)
        for uid, c in pairs(copies) do
            local a = tracked[uid]
            if c.da == da and pl and on_ground(a) then
                local l
                pcall(function() l = util.vec(a:K2_GetActorLocation()) end)
                if l and util.dist(l, pl) < 400 then key = uid; break end
            end
        end
    end
    if not (key and copies[key]) then return end
    local a = tracked[key]
    if on_ground(a) then
        pcall(function() a:K2_DestroyActor() end)
        stats.forced = stats.forced + 1
        log.warn("drops: picked up a copy that the game didn't remove - removed it (no duplicate)")
    end
    local da2 = drop_da(key)
    queue_refill(key, u)
    forget(key)
    send_take(key, u, da2)
end

local hook_fn = function(self, ItemUID, FromContainerUID, ActorRef)
    util.safe(on_dropped, "drops.capture", self, ItemUID, FromContainerUID, ActorRef)
end
local picked_fn = function(self, Info, ItemUID) util.safe(on_picked, "drops.picked", self, Info, ItemUID) end
local filled_fn = function(self) util.safe(on_filled, "drops.filled", self) end
local request_fn = function(self, ItemUID) util.safe(on_drop_request, "drops.request", ItemUID) end
local craft_drop_fn = function() util.safe(on_drop_request, "drops.request") end
local add_pre_fn = function(self, ActorRef) util.safe(on_add_actor_pre, "drops.add_pre", ActorRef) end
local add_post_fn = function() util.safe(on_add_actor_post, "drops.add_post") end
local begin_fn = function(self) util.safe(on_pickup_begin, "drops.pickup_begin", self) end
local rewards_fn = function() util.safe(on_rewards, "drops.rewards") end
local comp_move_fn = function(self, From, To)
    util.safe(function() on_comp_move(util.obj(From), util.obj(To)) end, "drops.comp_move")
end
local end_play_fn = function(self)
    util.safe(function()
        local owner
        pcall(function() owner = self:get():GetOwner() end)
        if util.addr(owner) and tracked_uid(owner) then util.mark(ended, owner) end
    end, "drops.end_play")
end
local equipped_fn = function(self, ActorRef, ContainerName, ItemUID)
    util.safe(function()
        if not util.same(self:get(), game.player()) then return end
        local actor, item
        pcall(function() actor = ActorRef:get() end)
        if not util.valid(actor) then return end
        pcall(function() item = uid_str(ItemUID:get()) end)
        for uid, a in pairs(tracked) do
            if util.same(a, actor) then
                log.info("drops: a dropped item was picked up here (equipped) - telling the other game")
                local da = drop_da(uid)
                queue_refill(uid, item)
                forget(uid)
                send_take(uid, item, da)
                return
            end
        end
        if shared() then
            local w = world_info(actor)
            if w then send_world(actor, w.cls, w.loc, w.da) end
        end
    end, "drops.equipped")
end

function drops.tick(dt)
    if not (cfg and cfg.mirror_drops) then return end
    now = now + dt
    if #finish > 0 then util.safe(finish_copies, "drops.finish") end
    if #rewards > 0 then util.safe(send_rewards, "drops.send_rewards") end
    if #refill > 0 then run_refills() end
    if next(resend) then util.safe(send_contents, "drops.send_contents") end
    if picking and now - picking.at > 0.2 then util.safe(on_add_actor_post, "drops.add_post_late") end
    check_in = check_in - dt
    if check_in <= 0 then
        check_in = 0.5
        util.ensure_hook(PLAYER .. ":JigMP_OnItemDropped", hook_fn)
        util.ensure_hook(JIG .. ":SetPickupContainerData", filled_fn)
        util.ensure_hook(JIG .. ":HandleServerDropRequest", request_fn)
        util.ensure_hook(JIG .. ":HandleServerFuncRequestCraftDrop", craft_drop_fn)
        if #filled > 0 and filled[#filled].at < now - 1 then filled = {} end
        util.ensure_hook(PLAYER .. ":JigMP_OnPickupAdded", picked_fn)
        util.ensure_hook(PLAYER .. ":JigMP_OnPickupEquipped", equipped_fn)
        util.ensure_hook(JIG .. ":ServerFunc_HandleRequestAddActorToContainer", add_pre_fn, add_post_fn)
        util.ensure_hook(PICKUP_COMP .. ":ReceiveEndPlay", end_play_fn)
        util.ensure_hook(JIG .. ":Handle Comp to Comp Move", comp_move_fn)
        util.ensure_hook(PICKUP_COMP .. ":ReceiveBeginPlay", begin_fn)
        util.ensure_hook(BEACON .. ":SpawnRewards", rewards_fn)
        if #begun > 0 and begun[#begun].at < now then begun = {} end
        if not shared() then
            tracked, copies, alias, finish, ended, contents, finished, unfilled = {}, {}, {}, {}, {}, {}, {}, {}
            resend, sent_list, held = {}, {}, {}
        end
        local pl
        pcall(function() pl = util.vec(game.player():K2_GetActorLocation()) end)
        for uid, a in pairs(tracked) do
            local here, why = on_ground(a)
            if here then
                seen[uid] = true
                if pl then util.safe(poll_parts, "drops.poll_parts", uid, a, pl) end
            end
            if not here and (why ~= "hidden" or seen[uid]) then
                log.info("drops: a dropped item was picked up here (" .. why .. ") - telling the other game")
                if held[uid] then queue_refill(uid, nil, held[uid]) end
                local da = drop_da(uid)
                forget(uid)
                send_take(uid, nil, da)
            end
        end
        -- after the check: a snapshot taken once the new mag is already in the inventory would hide it
        if next(unfilled) then util.safe(note_held, "drops.note_held") end
    end
    channel:pump(function(payload)
        local k = payload:sub(1, 1)
        if k == "D" or k == "T" then traded() end
        if k == "D" then util.safe(make, "drops.make", payload)
        elseif k == "W" then util.safe(remove_world, "drops.world", payload)
        elseif k == "I" then util.safe(take_content, "drops.content", payload)
        elseif k == "C" then util.safe(take_changed, "drops.changed", payload)
        elseif k == "P" then to_pair[#to_pair + 1] = payload; return
        else util.safe(remove, "drops.remove", payload) end
        -- host, more than two players: the other guests get it too; a pickup also removes the host's copy,
        -- which the copy of this module of whoever dropped it holds
        if k == "T" then peers.relay("mirror.drops", drops, function(m) m.relay_take(payload) end)
        else peers.relay("mirror.drops", drops, function(m) m.relay_send(payload) end) end
    end)
    if #to_pair > 0 then util.safe(pair_all, "drops.pair") end
end

-- host, a join (pair_all): the tracked drops lying here now
function drops.lines_for_join()
    local out = {}
    for uid, a in pairs(tracked) do
        local w = on_ground(a) and world_info(a)
        if w then out[#out + 1] = string.format("P %s %s %.1f %.1f %.1f %s", uid, w.cls, w.loc.X, w.loc.Y, w.loc.Z, w.da) end
    end
    return out
end

-- host: a join's save starts now (session.lua, after events.marks: these come after what the save holds)
function drops.join_started()
    if role ~= "host" or not (cfg and cfg.mirror_drops) then return end
    local n = 0
    peers.each("mirror.drops", function(m)
        for _, line in ipairs(m.lines_for_join()) do channel:send(line); n = n + 1 end
    end)
    if n > 0 then log.info(string.format("drops: told the joining player which %d saved pickup(s) are dropped items", n)) end
end

function drops.relay_send(p) channel:send(p) end
function drops.relay_take(p)
    util.safe(remove, "drops.remove", p)
    channel:send(p)
end

function drops.status()
    return string.format("drops sent %d, made %d, removed %d%s | world items taken: sent %d, removed %d, not here %d",
        stats.sent, stats.made, stats.removed, stats.forced > 0 and (", FORCED " .. stats.forced) or "",
        world_stats.sent, world_stats.removed, world_stats.missing)
end

-- Respawn/reload: the old world's objects are freed - drop them without touching them.
-- Item cleanup removes an old dropped item: the other game removes its copy too.
function drops.cleanup_remove(actor)
    if not alive(actor) then return false end
    local uid = tracked_uid(actor)
    local w = not uid and shared() and world_info(actor) or nil
    if not pcall(function() actor:K2_DestroyActor() end) then return false end
    if uid then
        forget(uid)
        channel:send("T " .. uid .. " " .. peers.my_slot())
    else
        util.mark(ended, actor)
        if w then channel:send(string.format("W %s %.1f %.1f %.1f %s %d", w.cls, w.loc.X, w.loc.Y, w.loc.Z, w.da, peers.my_slot())) end
    end
    return true
end

local function forget_world()
    mine, mine_w, to_pair = {}, {}, {}
    tracked, finish, finished, ended, filled, picking, begun, rewards, unfilled, refill = {}, {}, {}, {}, {}, nil, {}, {}, {}, {}
    resend, sent_list, held = {}, {}, {}
end
function drops.init(c, r, s)
    game.on_world_reset(forget_world)
    cfg, role, session = c, r, s
    if cfg.mirror_drops then log.info("drops: mirroring dropped items") end
end

return drops
