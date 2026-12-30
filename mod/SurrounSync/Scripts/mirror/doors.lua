-- Doors, gates and container lids open and close on both screens (and the town sirens sound on both).

local log = require("mirror.log")
local util = require("mirror.util")
local link = require("mirror.link")

local doors = {}

-- Garage doors you build (decompiled; GarageDoor2 is new in game build 27632406, GarageDoor was never synced):
-- OnInteractBuildable plays the door's montage up or down by Opened? (set when it ends, 1.83 s on; a press while it
-- moves does nothing), but only while PoweredOn?, else it tells this screen the door has no power. It moved in the
-- other player's game, so here it moves too: PoweredOn? is held for that one call (checked before the montage).
local function garage_press(o)
    local was = o["PoweredOn?"]
    o["PoweredOn?"] = true
    local ok, err = pcall(function() o:OnInteractBuildable(require("mirror.ghost").get()) end)
    o["PoweredOn?"] = was
    if not ok then error(err) end
end
local GARAGE = { flag = "Opened?", closed_when = false, open = garage_press, close = garage_press }

local KINDS = {
    BP_LockedDoor_C            = { flag = "Closed?", closed_when = true, toggle = "Event_Door", lock = "IsLocked?" },
    BP_WarehouseDoors_C        = { flag = "IsClosed", closed_when = true, toggle = "Event_Door" },
    -- (these two have their flag the wrong way round, decompiled 2026-12-29: Event_Door on Open? = true clears it and
    -- plays the opening; Open? comes back when they are shut)
    BP_ContainerDoors_C        = { flag = "Open?", closed_when = true, toggle = "Event_Door" },
    BP_BarrierGate_C           = { flag = "Open?", closed_when = true, toggle = "Event_Door" },
    -- Lab sliding doors (decompiled, player report 2026-11-01: "the doors will only open for the player that has
    -- opened them, meaning two key cards are needed"): a keycard sets Unlocked (whose OnRep turns the frame green and
    -- clears Locked) and slides the door with TL_DoorsKeycard; pressing an unlocked one plays that timeline back and
    -- forth. Copying only Locked, without the OnRep or the slide, left it shut and red on the other screen. Now the
    -- unlock is copied with its OnRep, and the door's slide (TL_DoorsKeycard forward = open) follows. The lab's
    -- circuit box unlocks its doors the same way (Unlocked + OnRep_Unlocked, no slide).
    BP_LaboratorySlidingDoor_C = {
        unlock = "Unlocked", after_unlock = function(o) o:OnRep_Unlocked() end,
        is_open = function(o)
            local t = o.TL_DoorsKeycard
            return t:GetPlaybackPosition() > 0.001 and not t:IsReversing()
        end,
        open = function(o) o.TL_DoorsKeycard:Play() end,
        close = function(o) o.TL_DoorsKeycard:Reverse() end,
    },
    -- The lab's light switches (decompiled): the circuit box's lever runs Event_LightSwitch on each of its LightSwitches
    -- (a toggle, which also flips the switch's own Switches); On? and Off? are each other's opposite, and OnRep_On? /
    -- OnRep_Off? set the switch's lamp and every light in its Lights (LightOn? + OnRep_LightOn?). Only the game whose
    -- player pulled the lever ever ran it. Copied as a state with its OnRep, not the toggle (a repeat can't flip it back).
    BP_LaboratoryLightSwitch_C = {
        flag = "On?", closed_when = false,
        open = function(o) o["On?"] = true; o["OnRep_On?"](o) end,
        close = function(o) o["Off?"] = true; o["OnRep_Off?"](o) end,
    },
    -- the lab's double entrance doors: a plain door (IsClosed, Event_Door), no keycard
    BP_LaboratoryEntranceDoors_C = { flag = "IsClosed", closed_when = true, toggle = "Event_Door" },
    Buildable_WoodenDoor_C     = { flag = "IsClosed", closed_when = true, toggle = "Event_OpenDoor", dot = true },
    Buildable_WoodenDoor2_C    = { flag = "IsClosed", closed_when = true, toggle = "Event_OpenDoor", dot = true },
    Buildable_WoodenGate_C     = { flag = "IsClosed", closed_when = true, toggle = "Event_OpenDoor", dot = true },
    Buildable_BunkerDoor_C     = { flag = "IsClosed", closed_when = true, toggle = "Event_OpenDoor", dot = true },
    Buildable_BarricadedMetalDoor_C = { flag = "IsClosed", closed_when = true, toggle = "Event_OpenDoor", dot = true },
    Buildable_GarageDoor_C     = GARAGE,
    Buildable_GarageDoor2_C    = GARAGE,
    -- Bunker entrances: the keycard scanner calls CallInteractOnObject on its doors (Open? flips when the
    -- door has finished moving). The scanner itself: only whether its keycard was used (the use eats it).
    BP_DoubleBunkerDoor_C          = { flag = "Open?", closed_when = false, toggle = "CallInteractOnObject" },
    BP_LargeBunkerEntrance_C       = { flag = "Open?", closed_when = false, toggle = "CallInteractOnObject" },
    BP_LargeBunkerEntrance_Small_C = { flag = "Open?", closed_when = false, toggle = "CallInteractOnObject" },
    -- game build 27632406's bunker garage doors (decompiled): CallInteractOnObject plays DoorTimeline, or reverses it
    -- when Open?; each update sets Open? by the way it runs; their power events do nothing
    BP_BunkerGarageDoors_C         = { flag = "Open?", closed_when = false, toggle = "CallInteractOnObject" },
    BP_BunkerScanner_C             = { lock = "KeycardRequired?" },
    -- Keycard doors (player report 2026-10-27: one area's doors took a keycard on each game). BP_KeycardDoor uses
    -- up a keycard on every opening and closes itself 30 min later; MC_OpenDoor(actor) only plays the opening
    -- (decompiled): the other game opens its copy with that, facing the other player, and never shuts it (each
    -- closes on its own timer). The keypad door works the same way.
    BP_KeycardDoor_C               = { flag = "Open?", closed_when = false, toggle = "MC_OpenDoor", open_only = true, by_actor = true },
    BP_KeycardDoor_Child_C         = { flag = "Open?", closed_when = false, toggle = "MC_OpenDoor", open_only = true, by_actor = true },
    BP_KeypadDoor_C                = { flag = "Open?", closed_when = false, toggle = "MC_OpenDoor", open_only = true, by_actor = true },
    -- The police station's garage shutter and the keycard hangar gates (decompiled; user 2026-11-10: "Police station
    -- shutter doesn't sync", "Prison door is not syncd"). The shutter's Event_OpenDoor plays its folding montage up or
    -- down by Open? (set at the montage's end; a press while it moves does nothing). The hangar's MC_OpenDoor(actor)
    -- opens it away from that actor, or closes it when open (Open? at the timeline's end; it shuts itself 30 min on).
    BP_PoliceStationGarageDoor_C   = { flag = "Open?", closed_when = false, toggle = "Event_OpenDoor" },
    BP_HangarDoor_C                = { flag = "Open?", closed_when = false, toggle = "MC_OpenDoor", by_actor = true },
    -- Town air raid sirens (decompiled; user 2026-11-10: only the host heard them): each game's siren goes off on its
    -- own random timer, or by hand. ActivateSiren fades its sound in and sets Playing (and its noise for zombies),
    -- DeactivateSiren fades it out; Event_Siren only sets the next random time. Copied as a state ("open" = playing).
    BP_Siren_C                     = {
        flag = "Playing", closed_when = false,
        open = function(o) o:ActivateSiren() end,
        close = function(o) o:DeactivateSiren() end,
    },
    -- The lab's secure doors (decompiled): Event_Door on a closed one always wants a keycard (Unlocked is set but never
    -- read there), so copying Unlocked alone opened nothing (report 2026-11-01). Re-traced 2026-11-01 (a9719e5 had the
    -- two timelines the wrong way round): the keycard opening is IsClosed = false + TL_Mechanism (its end plays TL_Doors,
    -- the slide); pressing an open one is TL_MechanismReverse, whose every update reverses TL_Doors, and TL_Doors back at
    -- its start sets IsClosed. Event_Close only runs TL_MechanismReverse backwards (moves no door). Opened from behind
    -- (Event_AutoDoor) the doors slide on another timeline, Timeline_0 then Timeline, which TL_Doors' reverse never
    -- undoes: a copy opened that way is closed by reversing Timeline too. From the start each time (a timeline left at
    -- its end by the last open or close would not run again).
    BP_LaboratorySecureDoors_C     = {
        flag = "IsClosed", closed_when = true, unlock = "Unlocked",
        open = function(o) o.IsClosed = false; o.TL_Mechanism:PlayFromStart() end,
        close = function(o)
            o.TL_MechanismReverse:PlayFromStart()
            if o.Timeline:GetPlaybackPosition() > 0.001 then o.Timeline:Reverse() end
            -- (TL_Doors never ran here: its end, which sets the flag, won't come)
            if o.TL_Doors:GetPlaybackPosition() <= 0.001 then o.IsClosed = true end
        end,
    },
    -- The lab's circuit boxes (decompiled 2026-12-29): pulling the levers unlocks its doors and flips its light
    -- switches (each copied above), then CanInteract? goes false: used up. In the other games it could still be pulled,
    -- which flipped the lights back. "Open" = used: its flag, no more sparks, lid and levers where the pull leaves them.
    -- "Unlocked" = its lid: the first press only opens that (DoorClosed? false, Timeline), the second pulls the levers.
    BP_LaboratoryCircuitBox_C      = {
        lock = "DoorClosed?", after_unlock = function(o) o.Timeline:Play() end,
        flag = "CanInteract?", closed_when = true, open_only = true,
        open = function(o)
            o["CanInteract?"] = false
            o.ParticleSystem:Deactivate()
            o.Door:K2_SetRelativeRotation({ Pitch = 0, Yaw = 120, Roll = 0 }, false, {}, false)
            o.Lever1:K2_SetRelativeLocation({ X = 7, Y = 9, Z = 28 }, false, {}, false)
            o.Lever2:K2_SetRelativeLocation({ X = 16, Y = 9, Z = 28 }, false, {}, false)
        end,
    },
    -- the lab stairwell's switches: Event_LightSwitch turns each of its Lights over (0 or 1.5), one after the other
    BP_LaboratoryStairwellLightSwitch_C = {
        toggle = "Event_LightSwitch",
        is_open = function(o) return o.Lights[1].PointLight.Intensity > 0.01 end,
    },
    -- The police station's lever: LeverToggled? is true while it is up. The pull also calls its Actors (the garage
    -- shutter, copied above); moving the lever alone doesn't.
    BP_Lever_C                     = {
        flag = "LeverToggled?", closed_when = true,
        open = function(o) o.LeverMovement:PlayFromStart() end,
        close = function(o) o.LeverMovement:Reverse() end,
    },
    -- radios: on = heard (the game only turns the sound's volume, 0.5 or 0)
    BP_Radio_C                     = {
        is_open = function(o) return o.Audio.VolumeMultiplier > 0.01 end,
        open = function(o) o.Audio:SetVolumeMultiplier(0.5) end,
        close = function(o) o.Audio:SetVolumeMultiplier(0.0) end,
    },
}

local POLL = 0.25
-- One class at a time; util.instances keeps the lists without walking every object in the game.
local RESCAN = 2.0
local EXPECT = 5.0

local cfg, role, session
local peer_live = function() return true end
local list = {}
local last = {}
local expect = {}
local mine, counter = {}, 0
local seen = {}
local pending = {}
local peer_blob = nil
local dirty = false
local active = false
local now, poll_in, scan_in = 0.0, 0.0, 0.0
local stats = { sent = 0, applied = 0, unlocked = 0, missing = 0 }
local doorlock = require("mirror.doorlock")
local vehlock = require("mirror.vehlock")
local lock_role, lock_session = nil, nil
-- each lock store on this link: its module, the host's blob, the guest's blob, and what was sent and taken
local function lock_link(m, out, back) return { m = m, out = out, back = back, blob = nil, sent = nil, ops_sent = nil, ack = 0, seen = {} } end
local LOCKS = { lock_link(doorlock, "locks", "lock_g"), lock_link(vehlock, "vlocks", "vlock_g") }

-- nil at the world's origin: a door that went with its camp (still listed until the garbage collection), or one whose
-- camp isn't in its place yet
local function key(obj, cls)
    local l = obj:K2_GetActorLocation()
    if math.abs(l.X) < 100 and math.abs(l.Y) < 100 and math.abs(l.Z) < 100 then return nil end
    return string.format("%s@%d,%d,%d", cls, math.floor(l.X / 10 + 0.5), math.floor(l.Y / 10 + 0.5), math.floor(l.Z / 10 + 0.5))
end

local CLASSES = {}
for cls in pairs(KINDS) do CLASSES[#CLASSES + 1] = cls end
table.sort(CLASSES)
-- Whose ReceiveBeginPlay tells util.instances about new ones (the Master/Lab doors have none).
local function bp(dir, cls) local n = cls:gsub("_C$", ""); return dir .. n .. "." .. cls end
-- (BP_WarehouseDoors has one but is in the master door group below, whose other doors have none: a group's walk
-- fills only the members asked with the same hooks, so the hooked one and the unhooked ones each walked the master
-- again - 7 walks of ~57 ms in 6.5 min in test-sync instead of 2. Unhooked, the group re-walks every 5 min.)
local HOOKS = {
    BP_LockedDoor_C = bp("/Game/Blueprints/Other/Doors/", "BP_LockedDoor_C"),
    BP_Radio_C = bp("/Game/Blueprints/Other/Radio/", "BP_Radio_C"),
}
for cls in pairs(KINDS) do
    if cls:find("^Buildable_") then HOOKS[cls] = bp("/Game/Blueprints/BuildingSystem/Actors/Doors/", cls) end
end
-- Children of one master (kit 2026-10-31, every class FindAllOf(BP_MasterDoor_C) returned in the world): one walk of
-- the master finds them all. Each class was its own 30-60 ms walk, one a frame, right after a join ("perf: doors took
-- 63 ms"). Every child is listed: a child outside the list puts util.instances back to one walk per class. The
-- others' masters (BP_MasterObject_C, Buildable_MASTER_C,
-- BP_LaboratoryMaster_C with its cables) hold many other classes.
local GROUP = {}
local MASTER_DOOR = { "BP_WarehouseDoors_C", "BP_ContainerDoors_C", "BP_BarrierGate_C", "BP_KeycardDoor_C",
    "BP_KeycardDoor_Child_C", "BP_KeypadDoor_C", "BP_HangarDoor_C", "BP_PoliceStationGarageDoor_C" }
util.instance_group("BP_MasterDoor_C", MASTER_DOOR)
for _, m in ipairs(MASTER_DOOR) do if KINDS[m] then GROUP[m] = "BP_MasterDoor_C" end end
local scan_idx = 0
local warm = 0

-- Doors that come after the first scan: a camp or event site brings its gate, container doors and radio along
-- (settlements hold the only barrier gates), a player builds one. Each class's turn comes round after ~80 s only, and
-- the doors without a BeginPlay were walked again after 5 min: a camp's gate opened before that was never told
-- (kit 2026-12-29: raised on the host, down for the guest who joined). So what arrives has its class looked at now.
local SITE_CLASSES = { "BP_BarrierGate_C", "BP_ContainerDoors_C", "BP_Radio_C" }
local SITE_AFTER, SITE_FOR = 2.0, 14.0   -- s after a site's start: its parts stand; a walk may have to wait its turn
local soon, soon_last = {}, false   -- class -> true: scanned before its turn; the last scan was such a one
local site_left, site_in, site_walk = 0.0, 0.0, false
local walks = require("mirror.peers").shared("door_walks")
for cls in pairs(HOOKS) do util.on_instance(cls, function() soon[cls] = true end) end
util.on_instance("PrefabMaster_C", function() site_left, site_in, site_walk = SITE_FOR, SITE_AFTER, true end)

local function rescan_class(cls)
    local objs, walked = util.instances(cls, HOOKS[cls], GROUP[cls])
    for id, d in pairs(list) do if d.cls == cls then list[id] = nil end end
    local kind = KINDS[cls]
    for _, o in ipairs(objs) do
        -- exact class only: a subclass listed under its parent too (BP_LargeBunkerEntrance_Small) would
        -- get each remote toggle twice - open and straight back shut
        local ok, id = false, nil
        if util.class_name(o) == cls then ok, id = pcall(key, o, cls) end
        if ok and id then list[id] = { obj = o, kind = kind, cls = cls } end
    end
    return walked
end

-- (one function for all: every door is read 4 times a second for each guest, a new one each time was garbage)
local r_open, r_unlocked
local function read_it(d)
    local kind, obj = d.kind, d.obj
    if kind.is_open then r_open = kind.is_open(obj) == true
    elseif kind.flag then r_open = (obj[kind.flag] == true) ~= kind.closed_when end
    if kind.lock then r_unlocked = obj[kind.lock] ~= true end
    if kind.unlock then r_unlocked = obj[kind.unlock] == true end
end
local function read(d)
    r_open, r_unlocked = nil, nil
    pcall(read_it, d)
    return r_open, r_unlocked
end

-- (this start of the module: my changes are numbered from 1 again, the other game must not take them for old news)
local RUN, peer_run = string.format("%x%04x", os.time(), math.random(0, 0xffff)), nil
local function put()
    local lines = {}
    for id, m in pairs(mine) do
        lines[#lines + 1] = string.format("%s%s %d %d %d %.3f", m.retold and "~" or "", id, m.n, m.open == nil and -1 or (m.open and 1 or 0),
            m.unlocked == nil and -1 or (m.unlocked and 1 or 0), m.dot or 0)
    end
    table.sort(lines)
    link.put_blob("doors", "=run " .. RUN .. "\n" .. table.concat(lines, "\n"))
    dirty = false
end

local function record(id, d, open, unlocked)
    counter = counter + 1
    local dot
    if d.kind.dot then pcall(function() dot = d.obj.DotProduct end) end
    mine[id] = { n = counter, open = open, unlocked = unlocked, dot = type(dot) == "number" and dot or nil }
    dirty = true
    stats.sent = stats.sent + 1
    log.debug(string.format("doors: %s -> %s%s", id, open == nil and "-" or (open and "open" or "closed"),
        unlocked and " (unlocked)" or ""))
end

local function nearest(id)
    local cls, x, y, z = id:match("^([^@]+)@(%-?%d+),(%-?%d+),(%-?%d+)$")
    if not cls then return nil end
    local best, best_d, best_id = nil, 10.0, nil
    for oid, d in pairs(list) do
        if d.cls == cls then
            local a, b, c = oid:match("@(%-?%d+),(%-?%d+),(%-?%d+)$")
            local dist = math.sqrt((a - x) ^ 2 + (b - y) ^ 2 + (c - z) ^ 2)
            if dist < best_d then best, best_d, best_id = d, dist, oid end
        end
    end
    return best, best_id
end
local function apply(id, e)
    local d = list[id] or nearest(id)
    if not d or not util.valid(d.obj) then return false end
    local open, unlocked = read(d)
    local want = { open = open, unlocked = unlocked, ["until"] = now + EXPECT }
    if (d.kind.lock or d.kind.unlock) and e.unlocked == true and unlocked == false then
        local ok = pcall(function()
            if d.kind.lock then d.obj[d.kind.lock] = false else d.obj[d.kind.unlock] = true end
        end)
        if ok and d.kind.after_unlock then ok = pcall(d.kind.after_unlock, d.obj) end
        want.unlocked = true
        stats.unlocked = stats.unlocked + 1
        log.info("doors: unlocked " .. id .. " (the other player opened it)" .. (ok and "" or " - FAILED"))
    end
    if (d.kind.toggle or d.kind.open) and e.open ~= nil and open ~= nil and e.open ~= open and (e.open or not d.kind.open_only) then
        local ex = expect[id]
        if not (ex and ex.open == e.open and now < ex["until"]) then
            local by = d.kind.by_actor and require("mirror.ghost").get() or nil
            local ok, err = pcall(function()
                if d.kind.open then (e.open and d.kind.open or d.kind.close)(d.obj); return end
                local f = d.obj[d.kind.toggle]; if by then f(d.obj, by) else f(d.obj) end
            end)
            if ok and e.open and d.kind.dot and e.dot then pcall(function() d.obj.DotProduct = e.dot end) end
            want.open = e.open
            stats.applied = stats.applied + 1
            log.debug("doors: " .. id .. " -> " .. (e.open and "open" or "closed") .. (ok and "" or (" FAILED: " .. tostring(err))))
        end
    end
    expect[id] = want
    return true
end

local function tri(v) if v == "1" then return true elseif v == "0" then return false end return nil end
local function count(t) local c = 0; for _ in pairs(t) do c = c + 1 end; return c end

local function take_peer()
    if not peer_blob then return end
    local run = peer_blob:match("^=run (%S+)")
    if run and run ~= peer_run then peer_run, seen = run, {} end
    for line in peer_blob:gmatch("[^\n]+") do
        local re, id, n, o, u, dot = line:match("^(~?)(%S+) (%d+) (%-?%d) (%-?%d) (%S+)$")
        n = tonumber(n)
        if id and n and n > (seen[id] or 0) then
            seen[id] = n
            local e = { open = tri(o), unlocked = tri(u), dot = tonumber(dot) }
            -- ("~": how the host saw it when it thought I had left. I hadn't, if I have a change of my own to it)
            local own = re == "~" and (mine[id] and id or select(2, nearest(id)))
            if own and mine[own] then e = nil end
            if e and not apply(id, e) then pending[id] = e end
        end
    end
end

-- Host: this copy's guest left. What it switched itself is in no list of mine (it was in its own), and mine may still hold
-- an older "open" for a door it shut after: whoever comes back read neither right (kit 2026-12-29: a radio, a stairwell's
-- lights and a lever). So every door somebody touched is told as it stands now. (A link that was only down for a while
-- looks the same from here: such a line is marked, and a guest who never left keeps its own changes.)
local touched, guest_here = {}, false
local function guest_left()
    local here = role == "host" and session.guest_in_world and session.guest_in_world() or false
    local left = guest_here and not here
    guest_here = here
    if not left then return end
    for id, d in pairs(list) do
        if util.valid(d.obj) then
            local open, unlocked = read(d)
            local m = mine[id]
            if (touched[id] or open or unlocked) and not (m and m.open == open and m.unlocked == unlocked) then
                record(id, d, open, unlocked)
                mine[id].retold = true
            end
            last[id] = { open = open, unlocked = unlocked }
        end
    end
end

local function set_active(on)
    if on == active then return end
    active = on
    last, expect, seen, pending = {}, {}, {}, {}
    if on then
        list, warm = {}, #CLASSES
        scan_in = RESCAN
        log.info(string.format("doors: syncing (%d doors here)", count(list)))
        take_peer()
    else
        mine = {}
        put()
        log.info("doors: stopped syncing")
    end
end

-- Door code locks (doorlock.lua) and vehicle locks (vehlock.lua), each its own store and blobs: the host sends its
-- locks plus the last of this guest's changes it took ("locks" / "vlocks"), a guest sends its changes ("lock_g" /
-- "vlock_g"). Not tied to door_sync: a lock holds whichever way doors sync.
local function sync_locks(L)
    local m = L.m
    if not peer_live() then
        -- (whoever joins next is a new guest game: nothing of theirs taken yet)
        L.blob, L.sent, L.ops_sent = nil, nil, nil
        L.ack, L.seen = 0, {}
        if lock_role ~= "host" then m.take(nil); m.left() end
        return
    end
    if lock_role == "host" then
        local g = link.get_blob(L.back)
        -- (this link's own vehicles module: the guest whose changes these are, so vehlock knows whose seat is whose)
        if g then L.ack = m.take_ops(g, L.seen, require("mirror.vehicles")) end
        local gen, run = m.gen(), tostring(L.seen.run)
        if not L.sent or gen ~= L.sent_gen or L.ack ~= L.sent_ack or run ~= L.sent_run then
            L.sent, L.sent_gen, L.sent_ack, L.sent_run = true, gen, L.ack, run
            link.put_blob(L.out, m.dump(L.ack, L.seen.run))
        end
        return
    end
    local b = link.get_blob(L.out)
    if b then L.blob = b end
    if not lock_session.in_world() then
        -- home: my own world's locks again, but changes made in the host's world (the last frame there too) still go
        -- to it until it took them (menu.lua keeps the link that long)
        m.take(nil)
        m.take_ack(L.blob)
    else
        m.take(L.blob or "ack 0")   -- (before the host's first: nobody's locks yet, my changes still queue)
    end
    local og = m.ops_gen()
    if og ~= L.ops_sent then L.ops_sent = og; link.put_blob(L.back, m.ops_text()) end
end

function doors.tick(dt)
    now = now + dt
    for _, L in ipairs(LOCKS) do util.safe(sync_locks, "doors.locks", L) end
    util.safe(vehlock.tick, "vehlock.tick", dt)
    local b = peer_live() and link.get_blob("doors") or nil
    if b then peer_blob = b; if active then take_peer() end end
    set_active(role == "host" or session.in_world())
    if not active then return end

    if warm > 0 then
        if rescan_class(CLASSES[warm]) then warm = warm - 1 end
        return
    end
    if site_left > 0 then
        site_left, site_in = site_left - dt, site_in - dt
        if site_in <= 0 then
            site_in = SITE_AFTER
            -- (one walk for the whole door group, GROUP)
            -- (and one for all guests of a host: each has its own copy of this module, all told of the site in one frame)
            if site_walk and os.clock() - (walks.at or -100) > 1.0 then
                walks.at = os.clock()
                util.instances_rewalk(SITE_CLASSES[1])
            end
            site_walk = false
            for _, cls in ipairs(SITE_CLASSES) do rescan_class(cls) end
        end
    end
    scan_in = scan_in - dt
    if scan_in <= 0 then
        scan_in = RESCAN
        -- (every other scan at most: classes whose doors keep coming don't keep the rest from their turn)
        local cls = not soon_last and next(soon) or nil
        soon_last = cls ~= nil
        if cls then soon[cls] = nil
        else
            scan_idx = scan_idx % #CLASSES + 1
            cls = CLASSES[scan_idx]
        end
        rescan_class(cls)
        for id, e in pairs(pending) do
            if apply(id, e) then pending[id] = nil end
        end
    end

    poll_in = poll_in - dt
    if poll_in > 0 then return end
    poll_in = POLL
    guest_left()
    for id, d in pairs(list) do
        if util.valid(d.obj) then
            local open, unlocked = read(d)
            local was = last[id]
            if not was then
                last[id] = { open = open, unlocked = unlocked }
                -- the host's world is what a guest joins, and the game saves no door: one that stands open, or is
                -- unlocked or switched on, when it is first seen here (opened before co-op started, or before this
                -- guest's link was made) is told too. The guest's stands the same already: nothing happens there.
                if role == "host" and (open or unlocked) then record(id, d, open, unlocked) end
            elseif open ~= was.open or unlocked ~= was.unlocked then
                last[id] = { open = open, unlocked = unlocked }
                touched[id] = true
                local ex = expect[id]
                if ex and now < ex["until"] and ex.open == open and ex.unlocked == unlocked then
                    expect[id] = nil
                else
                    record(id, d, open, unlocked)
                end
            end
        end
    end
    if dirty then put() end
end

function doors.status()
    if not active then return "doors: idle" end
    local p = count(pending)
    return string.format("doors: %d here, sent %d, applied %d, unlocked %d%s", count(list), stats.sent, stats.applied, stats.unlocked,
        p > 0 and (", waiting " .. p) or "")
end

-- A world load: the old world's doors are gone (the host stays active through it, so set_active never clears them),
-- and what this game opened or unlocked there belongs to that world - sent on, it would unlock a door of the next.
function doors.forget()
    list, last, expect, seen, pending, touched = {}, {}, {}, {}, {}, {}
    soon, site_left = {}, 0.0
    if next(mine) then mine = {}; put() end   -- (at once: the rescan after a load takes several ticks)
    if active then warm, scan_in = #CLASSES, RESCAN end
end

function doors.init(c, r, s, connected)
    cfg, role, session = c, r, s
    lock_role, lock_session = r, s
    vehlock.init(s)
    peer_live = connected or peer_live
    require("mirror.game").on_world_reset(doors.forget)
    if cfg.door_sync == false then role = "off"; session = { in_world = function() return false end } end
    log.info("doors: " .. (role == "off" and "off" or "ready"))
end

return doors
