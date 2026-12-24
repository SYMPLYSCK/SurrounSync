-- Searched loot containers looted for everyone (user 2026-11-01: "making containers looted for all after 1 loots them
-- and shows them looted for others"). A loot container's ContainerLooted (decompiled BP_LootContainer,
-- BP_MASTER_PicklockContainer, BP_MASTER_ToolRequiredContainer) turns true when it is first opened (OpenContainer,
-- after the hold-to-search). While it is true the container opens at once (no search again, no tool for a tool
-- container), its magnifier goes (the game's DistanceOutline timer, every 0.5 s) and the interact prompt shows it
-- looted (ShowLootContainerWidget reads the flag). Only the game where the player searched ever set it.
-- Here: a container opened here whose flag is true within a few seconds (a tool container sets it after OpenContainer)
-- is sent by its id (class@place, as loot.lua: the same map piece in both games), and the other game sets the flag on
-- its copy. A lock-pick container's IsLocked? goes false with it: the game ties the two (at load IsLocked? = not
-- ContainerLooted), so the other player doesn't pick a lock already picked. The game saves the flag itself.
-- Contents are loot.lua's; this is only the searched state. More than two players: the host passes a guest's on to
-- the other guests (peers.relay). A refill (Difficulty.Refill: the game that opened it runs the container's
-- Bind_Refill when its timer ends, which clears ContainerLooted and puts the magnifier back - decompiled; nothing
-- re-locks) goes the same way as "R <id>": the other game runs Bind_Refill on its copy, so it is searchable there
-- too and its next search is sent again.

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local events = require("mirror.events")
local peers = require("mirror.peers")

local looted = {}

local CLASSES = {
    "/Game/Inventory/Containers/BP_LootContainer.BP_LootContainer_C",
    "/Game/Inventory/Containers/ToolRequiredContainer/BP_MASTER_ToolRequiredContainer.BP_MASTER_ToolRequiredContainer_C",
    "/Game/Inventory/Containers/PicklockContainer/BP_MASTER_PicklockContainer.BP_MASTER_PicklockContainer_C",
}
local NEAR = 100          -- cm: the other game's copy of the container is at the same place (as loot.lua)
local WATCH_S = 3.0       -- s an opened container is watched for its flag
local RETRY_S = 15.0      -- s between tries for containers not loaded here yet (each try can walk a class: 30-40 ms)
local KEEP_S, KEEP_MAX = 600, 200

-- (reliable: a lost one leaves a searched container unsearched on the other screen for good)
local channel = events.reliable("looted", 64)
local role, session
local hook_in, retry_in, now = 0.0, 0.0, 0.0
local known = {}          -- id -> true: sent, or the other game's (never sent back)
local watch = {}          -- addr -> { a = actor, t = until }
local refills = {}        -- addr -> { a = actor, t = until }: Bind_Refill ran here, sent once the flag is clear
local applying = false    -- running Bind_Refill on the other game's say-so (its hook here is not a refill of mine)
local later = {}          -- id -> time it came (its container not found here yet)
local n_later = 0
local stats = { sent = 0, set = 0, later = 0, gave_up = 0, refills_sent = 0, refilled = 0 }
-- My refills wait here and go out REFILL_RATE a second: the game refills its containers all at once (~2000), and the
-- channel drops what the other game hasn't confirmed past 512 - the oldest searches and refills were lost (report
-- 2026-12-19, "looted has more unread messages than it keeps" every refill). A search sent meanwhile cancels its refill.
local REFILL_RATE = 40
local refill_q, refill_head, refill_tail, refill_queued, refill_budget = {}, 1, 0, {}, 0.0

local function shared() return role == "host" or (session ~= nil and session.in_world()) end

local function id_of(a)
    local l = a:K2_GetActorLocation()
    return string.format("%s@%d,%d,%d", util.class_name(a), math.floor(l.X / 10 + 0.5), math.floor(l.Y / 10 + 0.5),
        math.floor(l.Z / 10 + 0.5))
end

-- Containers by id: util.find_by_id walked the container's whole class for every message (FindAllOf, 30-40 ms for
-- each class not walked in the last 5 s, then two engine calls per container of it), and a world refill came as a run
-- of messages over many classes: 40-170 ms each, 1347 ms for 8 in one frame (report 2026-12-14), 35 frames of 100 ms+
-- (2026-12-19). Here the three masters' tracked lists (util.instances: one walk per world, BeginPlay adds, EndPlay
-- removes) are read into a table INDEX_MS a frame, once a message needs it; what comes in is applied INBOX_MS a frame.
-- (os.clock moves in whole ms in game, MSVC clock(): a budget ends on the tick after it, so COUNT caps a frame's work)
local SHORT = {}
for i, p in ipairs(CLASSES) do SHORT[i] = p:match("%.([^%.]+)$") end
local INDEX_MS, INDEX_COUNT, INBOX_MS, INBOX_COUNT = 1.0, 200, 2.0, 64
local REPASS_S = 15.0      -- s: a miss reads the lists again at most this often (a master loaded since is walked then)
local NOT_READY_S = 15.0   -- s: the table not done by then (lists never walked): find_by_id as before
-- A list only grows through BeginPlay: a container whose BeginPlay the hook never saw would stay missing for the 30 min
-- until util walks the class again (find_by_id walked every time). A miss walks the masters again, WALK_S after the
-- last walk; a walk that found nothing new doubles that, up to WALK_MAX_S (a container not loaded here misses too)
local WALK_S, WALK_MAX_S = 60.0, 1800.0
local ID_RX = "^([^@]+)@(%-?%d+),(%-?%d+),(%-?%d+)$"
local ix = { by_id = {}, by_cls = {}, by_addr = {}, pass = nil, on = false, ready = false, at = -100, need_at = 0.0,
             missed = false, walk_at = 0.0, gap = WALK_S, replay = {}, n_replay = 0, replay_go = false, replaying = false }
local inbox, inbox_i = {}, 1   -- what came, applied from inbox_i on (held while I'm not in their world, KEEP_MAX)

local function ix_add(o)
    local a = util.addr(o)
    if not a or ix.by_addr[a] or not util.valid(o) then return end
    local ok, id = pcall(id_of, o)
    local cls, x, y, z
    if ok and id then cls, x, y, z = id:match(ID_RX) end
    if not cls then return end
    local e = { a = o, addr = a, id = id, cls = cls, x = tonumber(x), y = tonumber(y), z = tonumber(z) }
    ix.by_addr[a] = e
    if not ix.by_id[id] then ix.by_id[id] = e end
    local c = ix.by_cls[cls]
    if not c then c = {}; ix.by_cls[cls] = c end
    c[a] = e
    return true
end
local function ix_drop(a)
    local e = ix.by_addr[a]
    if not e then return end
    ix.by_addr[a] = nil
    if ix.by_id[e.id] == e then ix.by_id[e.id] = nil end
    if ix.by_cls[e.cls] then ix.by_cls[e.cls][a] = nil end
end
-- (before the first pass in a world nothing is added: the pass reads the lists BeginPlay filled meanwhile)
for _, s in ipairs(SHORT) do util.on_instance(s, function(o) if ix.on then ix_add(o) end end) end
-- (an ended container's slot can come back as another object: out of the table, and never read from a pass's list,
-- which is read over several frames)
util.on_end(function(a)
    ix_drop(a)
    if ix.pass then ix.pass.ended[a] = true end
end)

local function ix_need()
    if ix.pass or (ix.ready and now - ix.at < REPASS_S) then return end
    if not ix.on then ix.on, ix.need_at, ix.walk_at = true, now, now end
    ix.pass, ix.at = { k = 0, ended = {} }, now
end
local function ix_usable() return ix.ready or (ix.on and now - ix.need_at >= NOT_READY_S) end
local function ix_step()
    local p = ix.pass
    if not p then return end
    local t0, n = os.clock(), 0
    while true do
        if not p.list then
            if p.k == #CLASSES then
                ix.pass, ix.ready = nil, true
                if p.rewalk then
                    if p.added > 0 then
                        ix.gap = WALK_S
                        log.every("looted.rewalk", 300, "looted: walking the containers again found " .. p.added
                            .. " their BeginPlay never brought")
                    else ix.gap = math.min(ix.gap * 2, WALK_MAX_S) end
                    if ix.n_replay > 0 then ix.replay_go = true end   -- (the refills that missed: once more)
                end
                if n_later > 0 then retry_in = 0 end   -- (what waits for a container: looked for in the new table)
                return
            end
            local w0 = util.walks
            local list, walked = util.instances(SHORT[p.k + 1], CLASSES[p.k + 1])
            if not walked then return end   -- (one walk a frame: this class's comes on a later one)
            local fresh = util.walks ~= w0
            -- (walked again on request: one walk a frame, TRACK_GAP apart - its walk can come frames later; 30 s at most)
            if p.rewalk and not fresh and now - (p.since or now) < 30 then p.since = p.since or now; return end
            p.k, p.list, p.i, p.since = p.k + 1, list, 1, nil
            if fresh then return end   -- (walked in this frame: read from the next)
        end
        local o = p.list[p.i]
        if o == nil then p.list = nil
        else
            p.i, n = p.i + 1, n + 1
            local a = util.addr(o)
            if a and not p.ended[a] and ix_add(o) and p.rewalk then p.added = p.added + 1 end
            if n >= INDEX_COUNT or os.clock() - t0 >= INDEX_MS / 1000 then return end
        end
    end
end

-- the container with that id here (nil: not here, or not in the table yet - then read again, REPASS_S at most)
local function find(id)
    if not ix.ready then return util.find_by_id(id, NEAR) end
    local e = ix.by_id[id]
    if not e then
        local cls, x, y, z = id:match(ID_RX)
        local c = cls and ix.by_cls[cls]
        if c then
            x, y, z = tonumber(x), tonumber(y), tonumber(z)
            local best = NEAR / 10   -- (ids count in 10 cm)
            for _, o in pairs(c) do
                local d = math.sqrt((o.x - x) ^ 2 + (o.y - y) ^ 2 + (o.z - z) ^ 2)
                if d < best then e, best = o, d end
            end
        end
    end
    if e and util.valid(e.a) and util.addr(e.a) == e.addr and util.class_name(e.a) == e.cls then return e.a end
    if e then ix_drop(e.addr) end
    ix.missed = true
    ix_need()
    return nil
end

local function is_looted(a)
    local v
    pcall(function() v = a.ContainerLooted end)
    return v == true
end

local function on_open(self)
    local a
    pcall(function() a = self:get() end)
    local k = util.valid(a) and util.addr(a)
    if k then watch[k] = { a = a, t = now + WATCH_S } end
end
local open_fn = function(self) util.safe(on_open, "looted.open", self) end

local function on_refill(self)
    if applying then return end
    local a
    pcall(function() a = self:get() end)
    local k = util.valid(a) and util.addr(a)
    if k then refills[k] = { a = a, t = now + WATCH_S } end
end
local refill_fn = function(self) util.safe(on_refill, "looted.refill", self) end

local function tell(id)
    if known[id] then return end
    known[id] = true
    refill_queued[id] = nil
    channel:send("S " .. id)
    stats.sent = stats.sent + 1
    log.debug("looted: searched " .. id .. " - sent")
end

-- the other game's searched container: ours searched too (false: not here yet)
local function set_on(id)
    local a = find(id)
    if not util.valid(a) then return false end
    if is_looted(a) then return true end
    local ok = pcall(function() a.ContainerLooted = true end)
    pcall(function() if a["IsLocked?"] == true then a["IsLocked?"] = false end end)
    stats.set = stats.set + 1
    log.info("looted: " .. id .. " searched by the other player - searched here" .. (ok and "" or " - FAILED"))
    return true
end

local function keep(id)
    if later[id] then return end
    if n_later >= KEEP_MAX then
        log.every("looted.full", 30, "looted: too many searched containers not loaded here - dropped " .. id)
        return
    end
    later[id], n_later = now, n_later + 1
    stats.later = stats.later + 1
end

-- the other game's container refilled: ours searchable again, by the game's own Bind_Refill (it keeps a storage
-- container as it is, like there); one not loaded here keeps the state its save gives it
local function refill_on(id)
    if later[id] then later[id], n_later = nil, n_later - 1 end
    local a = find(id)
    if not util.valid(a) then
        -- (not in the table: tried once more after the next walk, which finds one BeginPlay didn't bring)
        if ix.ready and not ix.replaying and not ix.replay[id] and ix.n_replay < KEEP_MAX then
            ix.replay[id], ix.n_replay = true, ix.n_replay + 1
        end
        return
    end
    if not is_looted(a) then return end
    applying = true
    local ok = pcall(function() a:Bind_Refill() end)
    applying = false
    if not ok then pcall(function() a.ContainerLooted = false end) end
    stats.refilled = stats.refilled + 1
    log.info("looted: " .. id .. " refilled on the other player's game - searchable here" .. (ok and "" or " (flag only)"))
end

local function apply(p)
    local kind, id = p:match("^([SR]) (%S+)$")
    if not id then return end
    if kind == "R" then
        known[id] = nil
        refill_on(id)
    else
        known[id] = true
        if ix.replay[id] then ix.replay[id], ix.n_replay = nil, ix.n_replay - 1 end   -- (searched since: that stands)
        if not set_on(id) then keep(id) end
    end
    -- (the host set it with a plain write no hook sees: the other guests hear it from here)
    peers.relay("mirror.looted", looted, function(m) m.relay_send(p) end)
end

function looted.relay_send(p)
    local kind, id = p:match("^([SR]) (%S+)$")
    if not id then return end
    if kind == "R" then known[id] = nil; channel:send(p); return end
    if known[id] then return end
    known[id] = true
    channel:send(p)
end

local function retry()
    for id, t in pairs(later) do
        if set_on(id) then
            later[id], n_later = nil, n_later - 1
        elseif now - t > KEEP_S then
            later[id], n_later = nil, n_later - 1
            stats.gave_up = stats.gave_up + 1
            log.info("looted: " .. id .. " never showed up here in " .. KEEP_S .. " s - dropped")
        end
    end
end

function looted.tick(dt)
    now = now + dt
    hook_in = hook_in - dt
    if hook_in <= 0 then
        hook_in = 2.0
        for _, c in ipairs(CLASSES) do
            util.ensure_hook(c .. ":OpenContainer", open_fn)
            util.ensure_hook(c .. ":Bind_Refill", refill_fn)
        end
    end
    local on = shared()
    for k, w in pairs(refills) do
        if not util.valid(w.a) then
            refills[k] = nil
        elseif not is_looted(w.a) then
            refills[k] = nil
            local ok, id = pcall(id_of, w.a)
            if ok and id then
                known[id] = nil
                if on and not refill_queued[id] then
                    refill_queued[id] = true
                    refill_tail = refill_tail + 1
                    refill_q[refill_tail] = id
                end
            end
        elseif now > w.t then
            refills[k] = nil
        end
    end
    for k, w in pairs(watch) do
        if not util.valid(w.a) then
            watch[k] = nil
        elseif is_looted(w.a) then
            watch[k] = nil
            if on then
                local ok, id = pcall(id_of, w.a)
                if ok and id then tell(id) end
            end
        elseif now > w.t then
            watch[k] = nil
        end
    end
    -- (after the searches: one seen this tick cancels its waiting refill first)
    refill_budget = math.min(REFILL_RATE, refill_budget + REFILL_RATE * dt)
    while on and refill_budget >= 1 and refill_head <= refill_tail do
        local id = refill_q[refill_head]
        refill_q[refill_head], refill_head = nil, refill_head + 1
        if refill_queued[id] then
            refill_queued[id] = nil
            channel:send("R " .. id)
            stats.refills_sent = stats.refills_sent + 1
            refill_budget = refill_budget - 1
            log.debug("looted: refilled " .. id .. " - sent")
        end
    end
    if refill_head > refill_tail then refill_q, refill_head, refill_tail = {}, 1, 0 end
    -- (the channel is pumped either way: it also sends mine. What comes while I'm not in their world waits; it used to
    -- be dropped, and the host's searches while I loaded in stayed unsearched here for good)
    channel:pump(function(p)
        if on or #inbox - inbox_i + 1 < KEEP_MAX then inbox[#inbox + 1] = p end
    end)
    if on and not ix.ready and (inbox_i <= #inbox or n_later > 0) then ix_need() end
    if on and ix.ready and ix.missed and not ix.pass and now - ix.walk_at >= ix.gap then
        ix.missed, ix.walk_at = false, now
        for _, s in ipairs(SHORT) do util.instances_rewalk(s) end
        ix.pass, ix.at = { k = 0, ended = {}, rewalk = true, added = 0 }, now
    end
    if ix.pass then util.safe(ix_step, "looted.index") end
    if on and ix.replay_go and not ix.pass then
        local t0, n = os.clock(), 0
        ix.replaying = true
        for id in pairs(ix.replay) do
            ix.replay[id], ix.n_replay, n = nil, ix.n_replay - 1, n + 1
            util.safe(refill_on, "looted.replay", id)
            if n >= INBOX_COUNT or os.clock() - t0 >= INBOX_MS / 1000 then break end
        end
        ix.replaying = false
        if ix.n_replay == 0 then ix.replay_go = false end
    end
    local usable = ix_usable()
    if on and usable and inbox_i <= #inbox then
        local t0, n = os.clock(), 0
        repeat
            local p = inbox[inbox_i]
            inbox_i, n = inbox_i + 1, n + 1
            util.safe(apply, "looted.apply", p)
        until inbox_i > #inbox or n >= INBOX_COUNT or os.clock() - t0 >= INBOX_MS / 1000
        if inbox_i > #inbox then inbox, inbox_i = {}, 1
        elseif inbox_i > 512 then
            local rest = {}
            for i = inbox_i, #inbox do rest[#rest + 1] = inbox[i] end
            inbox, inbox_i = rest, 1
        end
    end
    if n_later > 0 and usable then
        retry_in = retry_in - dt
        if retry_in <= 0 then retry_in = RETRY_S; retry() end
    end
end

function looted.status()
    return string.format("looted: sent %d, set %d%s", stats.sent, stats.set,
        n_later > 0 and (", waiting " .. n_later) or "")
end

-- a world load: the old world's containers are gone, and its ids name places in a world that isn't loaded any more
function looted.forget()
    known, watch, refills, later, n_later = {}, {}, {}, {}, 0
    refill_q, refill_head, refill_tail, refill_queued = {}, 1, 0, {}
    ix.by_id, ix.by_cls, ix.by_addr, ix.pass, ix.on, ix.ready, ix.at = {}, {}, {}, nil, false, false, -100
    ix.missed, ix.gap, ix.replay, ix.n_replay, ix.replay_go = false, WALK_S, {}, 0, false
end

function looted.init(c, r, s)
    role, session = r, s
    -- (a new session or another player on this link: peers.lua reuses the link's copy and runs init again. What the
    -- last player's game was told stayed "known", and the new one never heard of containers searched before it came;
    -- audit 2026-11-03)
    looted.forget()
    inbox, inbox_i = {}, 1
    if c and c.looted_sync == false then role, session = "off", nil end
    game.on_world_reset(looted.forget)
    log.info("looted: " .. (role == "off" and "off" or "ready"))
end

looted._test = { known = function() return known end, later = function() return later end, ix = function() return ix end,
    held = function() local t = {}; for i = inbox_i, #inbox do t[#t + 1] = inbox[i] end; return t end }

return looted
