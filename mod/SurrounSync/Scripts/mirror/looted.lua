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
-- too and its next search is sent again. The host also has the game clear an empty one, so that new loot is rolled.
-- Storage: the option on a searched BP_LootContainer that marks it for storage (MarkedAsStorageContainer; the two
-- masters above don't have it) is what keeps that refill off it: ProcessRefillContainer empties every container whose
-- DoesContainerRefillLoot? is true, and the mark turns that off. It was only set in the game of the player who picked
-- it: a guest's storage was an ordinary container on the host, whose refill emptied it for everyone (seen in two games
-- 2026-12-29; player report 2026-12-26 "dragging items in storages and the items keep disappearing"). It goes over as
-- "M <id>" / "U <id>" (unmarked); a 1.2.1 or older game ignores both. A mark waits until its container is here and has
-- kept it; the host's wait on disk with their world, as the put-ins kept for such a container do (loot.lua). The host
-- answers a guest's mark with the same one: both changing it at once end on the host's last word.

local log = require("mirror.log")
local fs = require("mirror.fs")
local util = require("mirror.util")
local game = require("mirror.game")
local events = require("mirror.events")
local jig = require("mirror.jig")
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
local MARK_OPTION = "Jig.InteractOptions.Option2"
local marks = {}          -- addr -> actor: its storage mark was changed here, told on the next tick
-- The other game's marks: id -> { v = true/false, t = when it was seen on the container here, n = times set }. One stays
-- until the container has kept it MARK_HOLD_S (its own save data can come in after BeginPlay and take it off again),
-- however long the container isn't here: the items in it depend on it.
local MARK_HOLD_S = 10.0
local MARK_TRIES = 5
local MARKS_FILE, MARKS_MAX = "mirror_coop_storage_marks.txt", 500   -- "<world>\t<id>\t<1|0>" lines; the most per world
local wait_mem = {}       -- a guest's (its world is a copy of the host's), or the host's before its world has a name
local wait = wait_mem     -- the table of the world played now (the host's: one of kept.by)
local kept = nil          -- shared by the 3-4 player copies: { by = { [world] = wait table }, loaded, due }
local wait_in, wait_ok, wait_mine = 0.0, true, true   -- (next look at which world it is; known; this copy sets them)
local marks_in = 0.0      -- s to the next try of the waiting marks
local stats = { sent = 0, set = 0, later = 0, gave_up = 0, refills_sent = 0, refilled = 0, marks_sent = 0, marked = 0 }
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

local ix_drop
local function ix_add(o)
    local a = util.addr(o)
    local had = a and ix.by_addr[a]
    if not a or (had and had.a == o) or not util.valid(o) then return end
    local ok, id = pcall(id_of, o)
    local cls, x, y, z
    if ok and id then cls, x, y, z = id:match(ID_RX) end
    if not cls then return end
    -- (containers have no EndPlay of their own, so their end isn't told, util.lua hook_end_play: the address of one that
    -- went with its camp can be a new container's by now - under the old one's id it was never found)
    if had then
        if had.id == id then had.a = o; return end
        ix_drop(a)
    end
    local e = { a = o, addr = a, id = id, cls = cls, x = tonumber(x), y = tonumber(y), z = tonumber(z) }
    ix.by_addr[a] = e
    if not ix.by_id[id] then ix.by_id[id] = e end
    if wait[id] then marks_in = 0 end   -- (before its refill timer can end)
    local c = ix.by_cls[cls]
    if not c then c = {}; ix.by_cls[cls] = c end
    c[a] = e
    return true
end
ix_drop = function(a)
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
                retry_in, marks_in = 0, 0   -- (what waits: looked for in the new table)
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

-- (a container without the option has no such property: UE4SS gives an empty object for it, not nil)
local function is_marked(a)
    local v
    pcall(function() v = a.MarkedAsStorageContainer end)
    return v == true
end

-- The storage option picked on a container here (Option1 opens it). The game flips the mark only on a searched one.
-- Seen in game 2026-12-29: this hook runs after the game's function, so the mark is already the new one here and there
-- is nothing to compare it with; it is read on the next tick, right whichever of the two runs first.
local function on_option(self, _, option)
    local a, tag
    pcall(function() a = self:get(); tag = option:get().TagName:ToString() end)
    if tag ~= MARK_OPTION then return end
    local k = util.valid(a) and util.addr(a)
    if k and is_looted(a) then marks[k] = a end
end
local option_fn = function(self, actor, option) util.safe(on_option, "looted.option", self, actor, option) end

local function refills_on()
    local v
    pcall(function()
        v = util.cdo("/Script/Engine.Default__KismetSystemLibrary"):GetConsoleVariableBoolValue("Difficulty.Refill")
    end)
    return v == true
end

-- The container on that very spot (2 steps of 10 cm for rounding), else nil and it is looked for again. find also gives
-- a neighbour of the same kind within a meter while the one meant isn't here: a mark on that one left the real storage
-- to the refill, and an unmark took a neighbour's off (review R2, 2026-12-29).
local function find_spot(id)
    local a = find(id)
    if not util.valid(a) then return nil end
    local ok, got = pcall(id_of, a)
    local cls, x, y, z = id:match(ID_RX)
    local cls2, x2, y2, z2
    if ok and got then cls2, x2, y2, z2 = got:match(ID_RX) end
    if cls and cls == cls2 and math.abs(x - x2) <= 2 and math.abs(y - y2) <= 2 and math.abs(z - z2) <= 2 then return a end
    ix.missed = true
    ix_need()
    return nil
end

local function kept_t()
    if kept then return kept end
    local init = { by = {}, loaded = false }
    local ok, t = pcall(function() return peers.shared("storage_marks", init) end)
    kept = ok and type(t) == "table" and t or init
    return kept
end
local function marks_path()
    local ok, d = pcall(function() return require("mirror.localdir").get() end)
    return ok and d and (d .. "\\" .. MARKS_FILE) or nil
end
local function load_marks()
    local k = kept_t()
    if k.loaded then return end
    local path = marks_path()
    if not path then return end
    k.loaded = true
    local n = 0
    for line in (fs.read(path) or ""):gmatch("[^\r\n]+") do
        local w, id, v = line:match("^([^\t]+)\t(%S+)\t([01])$")
        if w and id:match(ID_RX) then
            k.by[w] = k.by[w] or {}
            if not k.by[w][id] then k.by[w][id], n = { v = v == "1" }, n + 1 end
        end
    end
    if n > 0 then log.info("looted: " .. n .. " storage mark(s) from an earlier game wait for their container") end
end
local function save_marks()
    if role ~= "host" or wait == wait_mem then return end
    local k, path = kept_t(), marks_path()
    if not (path and k.loaded) then return end
    local out = {}
    for w, t in pairs(k.by) do
        for id, e in pairs(t) do out[#out + 1] = w .. "\t" .. id .. "\t" .. (e.v and "1" or "0") .. "\n" end
    end
    table.sort(out)
    if not fs.write(path, table.concat(out)) then
        log.error("looted: couldn't write " .. path .. " - waiting storage marks are only in memory until the game closes")
    end
end
-- Which world's marks wait is known; s to the next look. While the host's level loads its world has no name: what comes
-- then is about the world the guest still sees, the last one, and nothing is set on the new one's containers.
local function pick_wait()
    local w = role == "host" and util.world_key(session) or nil
    if w and w:find("[\t\r\n]") then w = nil end
    if role ~= "host" then
        wait, wait_ok = wait_mem, true
    elseif not w then
        wait_ok = wait == wait_mem
    else
        load_marks()
        local k = kept_t()
        k.by[w] = k.by[w] or {}
        wait, wait_ok = k.by[w], true
        if next(wait_mem) then
            for id, e in pairs(wait_mem) do wait[id] = e end
            wait_mem = {}
            save_marks()
        end
    end
    wait_mine = true
    if wait ~= wait_mem then
        local ok, m = pcall(function() return peers.main("mirror.looted") end)
        wait_mine = not ok or m == nil or m == looted
    end
    return (w or role ~= "host") and 2.0 or 0.2
end

-- the other game's mark: waits here first, whether its container is loaded or not
local function note(id, v)
    if not id:match(ID_RX) then return end
    local e = wait[id]
    if not e then
        local n = 0
        for _ in pairs(wait) do n = n + 1 end
        if n >= MARKS_MAX then
            log.every("looted.marks_full", 30, "looted: too many storage marks wait for containers not loaded here - dropped " .. id)
            return
        end
    end
    wait[id] = { v = v }
    if not e or e.v ~= v then save_marks() end
    marks_in = 0
    if kept then kept.due = true end   -- (the copy that sets them may be another one)
end

-- the other player's storage mark: ours the same way the game's option does it
local function set_mark(a, id, v)
    local ok = pcall(function() a.MarkedAsStorageContainer = v end)
    local ok2 = pcall(function() a.BP_JigMultiplayer["DoesContainerRefillLoot?"] = not v and refills_on() end)
    if v and not is_looted(a) then pcall(function() a.ContainerLooted = true end) end   -- (only a searched one has the option)
    stats.marked = stats.marked + 1
    log.info("looted: " .. id .. (v and " marked for storage by the other player - no refill empties it here either"
        or " no longer storage for the other player - it refills here again") .. (ok and ok2 and "" or " - FAILED"))
end

local function retry_marks()
    local gone = false
    for id, e in pairs(wait) do
        local a = find_spot(id)
        if a then
            if is_marked(a) == e.v then
                e.t = e.t or now
                if now - e.t >= MARK_HOLD_S then wait[id], gone = nil, true end
            elseif (e.n or 0) >= MARK_TRIES then
                wait[id], gone = nil, true
                log.warn("looted: " .. id .. " doesn't keep the other player's storage mark - gave up")
            else
                set_mark(a, id, e.v)
                e.t, e.n = now, (e.n or 0) + 1
            end
        end
    end
    if gone then save_marks() end
end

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
    local ok = false
    if role == "host" then
        -- What is in it is the host's word, and the game rolls new loot at the next open only for an inventory that its
        -- own refill has cleared (ProcessRefillContainer, which runs Bind_Refill too): with Bind_Refill alone it was
        -- searchable and empty for every player (kit 2026-12-29). Only one that is empty: never an item somebody left.
        pcall(function()
            local comp = a.BP_JigMultiplayer
            if util.valid(comp) and jig.surely_empty(comp) then
                comp:ProcessRefillContainer()
                ok = not is_looted(a)
            end
        end)
    end
    if not ok then ok = pcall(function() a:Bind_Refill() end) end
    applying = false
    if not ok then pcall(function() a.ContainerLooted = false end) end
    stats.refilled = stats.refilled + 1
    log.info("looted: " .. id .. " refilled on the other player's game - searchable here" .. (ok and "" or " (flag only)"))
end

local function apply(p)
    local kind, id = p:match("^([SRMU]) (%S+)$")
    if not id then return end
    if kind == "R" then
        known[id] = nil
        refill_on(id)
    elseif kind == "M" or kind == "U" then
        if kind == "M" then known[id], refill_queued[id] = true, nil end   -- (storage: my refill of it is no news)
        note(id, kind == "M")
        if role == "host" then channel:send(p) end   -- (the last word, after any of mine it crossed)
    else
        known[id] = true
        if ix.replay[id] then ix.replay[id], ix.n_replay = nil, ix.n_replay - 1 end   -- (searched since: that stands)
        if not set_on(id) then keep(id) end
    end
    -- (the host set it with a plain write no hook sees: the other guests hear it from here)
    peers.relay("mirror.looted", looted, function(m) m.relay_send(p) end)
end

function looted.relay_send(p)
    local kind, id = p:match("^([SRMU]) (%S+)$")
    if not id then return end
    if kind == "M" or kind == "U" then channel:send(p); return end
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
        util.ensure_hook(CLASSES[1] .. ":OnExecuteInteract", option_fn)
    end
    local on = shared()
    wait_in = wait_in - dt
    if wait_in <= 0 then wait_in = pick_wait() end
    for k, a in pairs(marks) do
        marks[k] = nil
        if on and util.valid(a) then
            local v = is_marked(a)
            local ok, id = pcall(id_of, a)
            if ok and id then
                refill_queued[id] = nil
                if wait[id] then wait[id] = nil; save_marks() end   -- (the player here has the last word)
                channel:send((v and "M " or "U ") .. id)
                stats.marks_sent = stats.marks_sent + 1
                log.info("looted: " .. id .. (v and " marked for storage" or " no longer storage") .. " - telling the other game")
            end
        end
    end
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
        local mark = p:find("^[MU] ")
        -- (the host's go to the waiting ones at once: the inbox is emptied when a guest's link starts over)
        if mark and role == "host" then util.safe(apply, "looted.apply", p)
        elseif on or mark or #inbox - inbox_i + 1 < KEEP_MAX then inbox[#inbox + 1] = p end
    end)
    local waiting = n_later > 0
    local marks_wait = on and wait_ok and wait_mine and next(wait) ~= nil
    if on and not ix.ready and (inbox_i <= #inbox or waiting or marks_wait) then ix_need() end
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
    if waiting and usable then
        retry_in = retry_in - dt
        if retry_in <= 0 then retry_in = RETRY_S; retry() end
    end
    if marks_wait and usable then
        if kept and kept.due then kept.due, marks_in = nil, 0 end
        marks_in = marks_in - dt
        if marks_in <= 0 then marks_in = RETRY_S; util.safe(retry_marks, "looted.marks") end
    end
end

function looted.status()
    local w = 0
    for _ in pairs(wait) do w = w + 1 end
    return string.format("looted: sent %d, set %d%s, storage marks sent %d, set %d%s", stats.sent, stats.set,
        n_later > 0 and (", waiting " .. n_later) or "", stats.marks_sent, stats.marked, w > 0 and (", waiting " .. w) or "")
end

-- a world load: the old world's containers are gone, and its ids name places in a world that isn't loaded any more
function looted.forget()
    known, watch, refills, later, n_later = {}, {}, {}, {}, 0
    -- (the host's waiting marks stay: a respawn loads the same world again; which one it is, the next tick looks up)
    local mem = wait == wait_mem
    marks, wait_mem = {}, {}
    if mem then wait = wait_mem end
    for _, e in pairs(wait) do e.t, e.n = nil, nil end
    wait_in, marks_in = 0, 0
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
