-- Things of the map that every game rolls for itself follow the host.
--
-- Decompiled 2026-12-29 (game build 27708476) and compared between two running games: at each load a hidden cache
-- picks one of its two spots, a keycard briefcase and a special item one of theirs, an area gets its crate (or, once
-- looted, now and then a compound crate), half of the land mines take themselves away, and each random infestation
-- point rolls its nest. None of it is saved, so a guest's copy of the host's world had its own set: 19 mines only on
-- the host and 23 only on the guest, 6 containers here and 4 there. And what a player destroyed before somebody
-- joined (a mine, a turret, a camera, a barrel) stood there again for the one who joined.
--
-- The host sends where its own stand; a guest takes its others away and places the host's. What blows up while both
-- are there goes by throwables.lua at once (blast and all); this list only sees to it that both have the same ones.
-- Parts of an event site or a camp come and go with it (prefabs.lua, camps.lua): only the ones that can be destroyed
-- are looked at there, and a quest's own camp is left alone.

local log = require("mirror.log")
local util = require("mirror.util")
local link = require("mirror.link")
local game = require("mirror.game")
local peers = require("mirror.peers")
local loottables = require("mirror.loottables")

local rolled = {}

local CHECK_EVERY, BUSY_EVERY = 2.0, 0.5
local HOST_SETTLE, GUEST_SETTLE = 20.0, 22.0   -- the areas place their crates 10 to 17 s after a load
local SAME = 100.0           -- cm: one of that class this close is the same one
local MISS_CHECKS = 3        -- checks in a row without a match before one here goes (a blast is told at once)
local MINE_TRIES = 6         -- a mine takes itself away in half of its BeginPlays, a placed one too (kit: 20 of 40)
local MAX_PLACED = 3         -- placed per check (a container: one)

local LOOT = "/Game/Inventory/Containers/BP_LootContainer.BP_LootContainer_C"
local NEST = "/Game/Infestation/BP_Infestation.BP_Infestation_C"
local function box(id, path) return { id = id, path = path, hooks = LOOT, place = true, loot = true } end
local function bang(id, path, hooked) return { id = id, path = path, hooks = hooked and path or nil, sites = true } end
-- place: a guest places the host's; loot: a container (its loot tables must be in memory first); sites: also those that
-- are part of an event site; hooks: whose BeginPlay tells about new ones (the containers call their master's)
local KINDS = {
    box("cache", "/Game/Inventory/Containers/Containers/HiddenCache/Container_HiddenCache.Container_HiddenCache_C"),
    box("case", "/Game/Inventory/Containers/Containers/Keycards/BP_KeycardBriefcaseContainer.BP_KeycardBriefcaseContainer_C"),
    box("special", "/Game/Inventory/Containers/Containers/Special/Container_SpecialItemSpawner.Container_SpecialItemSpawner_C"),
    box("area", "/Game/Inventory/Containers/Containers/Special/Container_POICrate.Container_POICrate_C"),
    box("compound", "/Game/Inventory/Containers/Containers/Special/Container_CompoundCrate.Container_CompoundCrate_C"),
    { id = "mine", path = "/Game/Blueprints/Other/Objects/BP_Landmine.BP_Landmine_C", place = true, tries = MINE_TRIES,
      hooks = "/Game/Blueprints/Other/Objects/BP_Landmine.BP_Landmine_C" },
    -- (the random ones only: the map's own nests are saved, infest.lua has their health and end)
    { id = "nest", path = NEST, hooks = NEST, group = "BP_Infestation_C", place = true, nest = true },
    bang("turret", "/Game/AI/BP_BanditTurret_AI.BP_BanditTurret_AI_C", true),
    bang("guard", "/Game/AI/BP_SurvivorTurret_AI.BP_SurvivorTurret_AI_C", true),
    bang("camera", "/Game/AI/BP_SecurityCamera_AI.BP_SecurityCamera_AI_C", false),
    bang("barrel", "/Game/Blueprints/Other/ExplosiveBarrel/BP_ExplosiveBarrelMaster.BP_ExplosiveBarrelMaster_C", true),
}
local BY_ID = {}
for _, k in ipairs(KINDS) do k.cls = k.path:match("%.([^%.]+)$"); BY_ID[k.id] = k end

local role, session
local peer_live = function() return true end
local tick_in, here_for = 0.0, 0.0
local last_sent, want = nil, nil
local facts = {}             -- addr -> { X, Y, Z, P, Yw, R, skip, text, missed }: what stands there; missed = checks in a
                             -- row the host didn't have it
local had = {}               -- the host's line -> true: matched or placed here once, never placed again
local busy = false
local stats = { sent = 0, removed = 0, placed = 0, waiting = 0 }
-- (a host of 6 has five copies of this module: one reads the world, all send what it read)
local read = peers.shared("rolled")
local spots = peers.shared("rolled_spots")   -- addr -> the fact of what stands there, for all of them (rolled.stood)

local function at_origin(l) return math.abs(l.X) < 100 and math.abs(l.Y) < 100 and math.abs(l.Z) < 100 end

local function mesh_path(o, field)
    local p
    pcall(function() local m = o[field]; if util.valid(m) then p = m:GetFullName():match("^%S+ (%S+)$") end end)
    return p or "-"
end

-- nil: not one of ours (yet)
local function fact(o, k)
    local a = util.addr(o)
    if not a then return nil end
    -- The place is asked every time (6 us): a mine that ends isn't told by EndPlay (kit 2026-12-29: no class without a
    -- ReceiveEndPlay of its own is), it stays listed until the garbage collection, and then its address can come back
    -- as another mine - which passed for the old one, "not the host's", and was taken away.
    local l, r
    pcall(function() l = o:K2_GetActorLocation() end)
    -- (at the world's origin: destroyed, a site's part that isn't in its place yet, or a template)
    if not l or at_origin(l) then facts[a], spots[a] = nil, nil; return nil end
    local f = facts[a]
    if f and math.abs(f.X - l.X) + math.abs(f.Y - l.Y) + math.abs(f.Z - l.Z) < 1 then return not f.skip and f or nil end
    pcall(function() r = o:K2_GetActorRotation() end)
    f = { X = l.X, Y = l.Y, Z = l.Z, P = r and r.Pitch or 0, Yw = r and r.Yaw or 0, R = r and r.Roll or 0, missed = 0 }
    spots[a] = f
    local site
    pcall(function() local p = o:GetParentActor(); if util.valid(p) then site = util.class_name(p) end end)
    if site and (not k.sites or site:find("^Prefab_Quest")) then f.skip = true end
    if k.nest then
        local random = false
        pcall(function() random = util.class_name(o) == k.cls and o["RandomInfestation?"] == true end)
        if not random then
            -- (one placed a moment ago has the flag set right after: asked again, not remembered)
            return nil
        end
    end
    f.text = string.format("%.1f %.1f %.1f %.1f %.1f %.1f", f.X, f.Y, f.Z, f.P, f.Yw, f.R)
    if k.nest then f.text = f.text .. " " .. mesh_path(o, "NormalMesh") .. " " .. mesh_path(o, "DestroyedMesh") end
    facts[a] = f
    return not f.skip and f or nil
end

-- what stands here of one kind; second result: false while its class isn't walked yet
local function present(k)
    local list, walked = util.instances(k.cls, k.hooks, k.group)
    if not walked then return nil, false end
    local out = {}
    for _, o in ipairs(list) do
        if util.valid(o) then
            local f = fact(o, k)
            if f then out[#out + 1] = { o = o, f = f } end
        end
    end
    return out, true
end

local function host_tick()
    if here_for < HOST_SETTLE or not util.valid(game.player()) then return end
    local c = os.clock()
    if not read.at or c - read.at >= CHECK_EVERY * 0.9 then
        local lines, n = {}, 0
        for _, k in ipairs(KINDS) do
            local list, walked = present(k)
            -- (one class is walked a frame: the rest next check, and nothing is sent before every one was)
            if not walked then busy = true; return end
            local t = {}
            for _, p in ipairs(list) do t[#t + 1] = p.f.text end
            table.sort(t)
            n = n + #t
            lines[#lines + 1] = "=" .. k.id
            for _, s in ipairs(t) do lines[#lines + 1] = s end
        end
        read.at, read.body, read.n = c, table.concat(lines, "\n"), n
    end
    if read.body ~= last_sent then
        if not last_sent then log.info("rolled: the host's caches, crates, mines, turrets and random nests: " .. read.n) end
        last_sent, stats.sent = read.body, read.n
        link.put_blob("rolled", read.body)
    end
end

local function parse(body)
    local out, list, id = {}, nil, nil
    for line in body:gmatch("[^\n]+") do
        local h = line:match("^=(%a+)$")
        if h then id, list = h, {}; out[h] = list
        elseif list then
            local x, y, z, p, yw, r, rest = line:match("^(%S+) (%S+) (%S+) (%S+) (%S+) (%S+)(.*)$")
            x, y, z = tonumber(x), tonumber(y), tonumber(z)
            if x and y and z then
                local m, d = rest:match("^ (%S+) (%S+)$")
                list[#list + 1] = { X = x, Y = y, Z = z, P = tonumber(p) or 0, Yw = tonumber(yw) or 0, R = tonumber(r) or 0,
                                    mesh = m, broken = d, key = id .. " " .. line }
            end
        end
    end
    return out
end

local function dress_nest(a, w)
    pcall(function() a["RandomInfestation?"] = true end)
    local m, d = w.mesh ~= "-" and util.find(w.mesh), w.broken ~= "-" and util.find(w.broken)
    if util.valid(d) then pcall(function() a.DestroyedMesh = d end) end
    if util.valid(m) then pcall(function() a.NormalMesh = m; a.StaticMesh:SetStaticMesh(m) end) end
    pcall(function() a.NS_InfestationDust:SetVisibility(true, false) end)
end

-- true when it stands; nil: not now (its class or the loot tables aren't in memory), false: it took itself away
local function place(k, w)
    -- (only a class already loaded here: loading one from Lua can stall the game, L-014)
    local cls = util.find(k.path)
    if not util.valid(cls) then
        log.every("rolled.nocls." .. k.id, 60, "rolled: " .. k.cls .. " isn't loaded here - the host's isn't placed yet")
        return nil
    end
    if k.loot then
        -- (its BeginPlay would load the missing loot tables inside our SpawnActor: loottables.lua)
        local unpinned = loottables.missing() > 0
        if not loottables.ready() or unpinned then return nil end
    end
    for _ = 1, k.tries or 1 do
        local a
        pcall(function() a = game.world():SpawnActor(cls, { X = w.X, Y = w.Y, Z = w.Z }, util.rot(w.P, w.Yw, w.R)) end)
        -- (one that took itself away inside our SpawnActor is still valid, and IsActorBeingDestroyed reads false again: it
        -- is at the world's origin. Asked by that flag, 12 of the host's mines counted as placed and weren't there)
        local l
        if util.valid(a) then pcall(function() l = a:K2_GetActorLocation() end) end
        if l and not at_origin(l) then
            -- never saved, as the game's own (this guest may host the Realm next)
            pcall(function()
                local tag = FName("EMS_SkipSave")
                if not a:ActorHasTag(tag) then local t = a.Tags; t[t:GetArrayNum() + 1] = tag end
            end)
            if k.nest then dress_nest(a, w) end
            return true
        end
    end
    return false
end

local function guest_kind(k, list, placed)
    local here, walked = present(k)
    if not walked then busy = true; return placed end
    local used, missing = {}, {}
    for _, w in ipairs(list) do
        local best, bd
        for i, p in ipairs(here) do
            if not used[i] then
                local d = util.dist(p.f, w)
                if d < SAME and (not bd or d < bd) then best, bd = i, d end
            end
        end
        if best then
            used[best], had[w.key], here[best].f.missed = true, true, 0
        elseif k.place and not had[w.key] then missing[#missing + 1] = w end
    end
    for i, p in ipairs(here) do
        if not used[i] then
            p.f.missed = p.f.missed + 1
            if p.f.missed < MISS_CHECKS then busy = true
            elseif pcall(function() p.o:K2_DestroyActor() end) then
                stats.removed = stats.removed + 1
                log.debug(string.format("rolled: took this game's %s at %.0f, %.0f away - the host has none there", k.id, p.f.X, p.f.Y))
            end
        end
    end
    for _, w in ipairs(missing) do
        if placed >= MAX_PLACED or (k.loot and placed > 0) then busy = true; break end
        local ok = place(k, w)
        if ok == nil then stats.waiting = stats.waiting + 1; break end
        placed = placed + (k.loot and MAX_PLACED or 1)
        busy = true
        if ok then
            had[w.key] = true
            stats.placed = stats.placed + 1
            log.debug(string.format("rolled: the host's %s at %.0f, %.0f placed here", k.id, w.X, w.Y))
        end
    end
    return placed
end

local function guest_tick()
    local body = peer_live() and link.get_blob("rolled") or nil
    if body then
        want = parse(body)
        -- (gone from the host's list: one that comes there again later is a new one)
        local still = {}
        for _, list in pairs(want) do for _, w in ipairs(list) do still[w.key] = had[w.key] end end
        had = still
    end
    if not want or here_for < GUEST_SETTLE then return end
    stats.waiting = 0
    local before, placed = stats.removed + stats.placed, 0
    for _, k in ipairs(KINDS) do
        if want[k.id] then placed = guest_kind(k, want[k.id], placed) end
    end
    if stats.removed + stats.placed > before then
        log.every("rolled.work", 10, string.format("rolled: matching the host's world: took %d away, placed %d", stats.removed, stats.placed))
    end
end

function rolled.tick(dt)
    local there = role == "host" or (role == "guest" and session and session.in_world())
    if not there then
        -- (the host's list is kept: the link hands a list out once, and the same one may still hold when I'm back)
        if role == "guest" then here_for, had, facts = 0.0, {}, {} end
        return
    end
    here_for = here_for + dt
    tick_in = tick_in - dt
    if tick_in <= 0 then
        busy = false
        util.safe(role == "host" and host_tick or guest_tick, "rolled." .. role)
        tick_in = busy and BUSY_EVERY or CHECK_EVERY
    end
    return tick_in   -- (phase1 naps until the next check, as prefabs.tick)
end

function rolled.status()
    if role == "host" then return "rolled: sending " .. stats.sent end
    return string.format("rolled: took %d away, placed %d%s", stats.removed, stats.placed,
        stats.waiting > 0 and ", more wait for their class" or "")
end

-- Where one of these stood when it was last looked at. A hook on a Blueprint function runs after it: a mine or a camera
-- that blew up is destroyed by then and says 0,0,0 (throwables.lua tells the other games where the blast was).
function rolled.stood(o)
    local f = spots[util.addr(o) or 0]
    return f and { X = f.X, Y = f.Y, Z = f.Z } or nil
end

-- a new world: its objects are new, and its own rolls run first
function rolled.forget()
    facts, had, last_sent, here_for = {}, {}, nil, 0.0
    for a in pairs(spots) do spots[a] = nil end
    read.at, read.body = nil, nil
end

function rolled.init(c, r, s, connected)
    role, session = r, s
    peer_live = connected or peer_live
    if c and c.rolled_sync == false then role = "off" end
    game.on_world_reset(rolled.forget)
    last_sent, want, here_for, tick_in, had, facts = nil, nil, 0.0, 0.0, {}, {}
end

return rolled
