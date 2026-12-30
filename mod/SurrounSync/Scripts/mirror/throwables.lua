-- Grenades and other thrown items, and launcher projectiles, seen on both screens. Also what goes up in one game (barrels,
-- mines, turrets, cameras: BLASTS) and the zombie boss's rock.

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local ghost = require("mirror.ghost")
local events = require("mirror.events")
local audio = require("mirror.audio")
local peers = require("mirror.peers")
local rolled = require("mirror.rolled")

local throwables = {}

local DIR = "/Game/Blueprints/Throwables/"
local PDIR = "/Game/Inventory/Items/Other/ItemProjectiles/"
local KINDS = {
    BP_Throwable_Frag = "boom", BP_Throwable_PipeBomb = "boom", BP_Throwable_Molotov = "fire",
    BP_Throwable_NoiseMaker = "noise",
    BP_ProjectileGrenade = "boom", BP_ProjectileRocket = "boom", BP_FlareRoundProjectile = "fly", BP_ProjectileArrow = "fly",
}
-- The launcher rounds have no BeginPlay of their own, nor has their master (decompiled 2026-11-10): the hook on it
-- never stood, so a rocket or grenade-launcher shot was never told (user 2026-11-10: only the shooter saw it and its
-- explosion). Their construction script runs inside SpawnActor, with the owner and the place already set.
local BEGIN = { BP_ProjectileRocket = "UserConstructionScript", BP_ProjectileGrenade = "UserConstructionScript" }
local function class_path(cls)
    local d = cls:find("^BP_Throwable") and DIR or PDIR
    return d .. cls .. "." .. cls .. "_C"
end
local GS = "/Script/Engine.Default__GameplayStatics"
local HEARING = "/Script/AIModule.Default__AISense_Hearing"
local FX = {
    explosion = "/Game/PolygonFiles/PolygonMilitary/FX/FX_Explosion_New.FX_Explosion_New",
    boom_cue = "/Game/Audio/WARFARE_SOUNDS/Explosion_Fire_Gas/Cues/explosion_large_06_Cue.explosion_large_06_Cue",
    burn = "/Game/Blueprints/Other/ExplosiveBarrel/M_Burn.M_Burn",
    molotov = "/Game/PolygonFiles/PolygonApocalypse/ParticleFX/Other/ParticleFX/FX_MolotovEffect.FX_MolotovEffect",
    fire_cue = "/Game/Audio/WARFARE_SOUNDS/Explosion_Fire_Gas/Cues/MolotovFire.MolotovFire",
    firecracker = "/Game/Audio/firecracker_Cue.firecracker_Cue",
}
local SEND_EVERY = 1 / 15
local FIRE_TIME = 10.0
-- The noise maker keeps calling the AI (its Event_Noise timer, kit 2026-10-29: every 2 s from 5 to 19 s after it
-- goes off; the actor itself lingers longer). The other player's one does that here for as long, or until its "E".
local LURE_EVERY, LURE_MAX = 2.0, 20.0
local OWN_REACH = 250

local cfg
local channel = events.new("throws", 32, 4)
local mine = {}
local counter = 0
local copies = {}
local made = {}
local fires = {}
local lures = {}   -- n -> { loc, next, until }: the other player's noise maker still calling the AI
local now, send_in = 0.0, 0.0
local diag_left = 5

local function short_of(a) return ((util.class_name(a) or ""):gsub("_C$", "")) end
local function loc_of(a)
    local l
    pcall(function() l = a:K2_GetActorLocation() end)
    if l and l.X == 0 and l.Y == 0 and l.Z == 0 then return nil end
    return l
end
local function fmt(l) return string.format("%.0f %.0f %.0f", l.X, l.Y, l.Z) end

-- A copy's BeginPlay runs inside SpawnActor, before make_copy can mark it as made: standing within OWN_REACH
-- of the thrower, the copy (no owner) passed as our own throw and was sent back - the thrower's game did the
-- same with that one: 2-8 grenades from one throw, each going off, only the real one hurting (player report
-- 2026-10-27; logs show copies reaching on_begin: "a BP_Throwable_Frag began - not ours? owner nil").
local making = false
-- (more than two players: a copy another player's link made isn't ours either)
function throwables.made_here(addr) return made[addr] == true or making end
local function made_anywhere(addr)
    if made[addr] or making then return true end
    local hit = false
    require("mirror.peers").each("mirror.throwables", function(m) if not hit and m ~= throwables and m.made_here(addr) then hit = true end end)
    return hit
end

local function on_begin(a)
    if not util.valid(a) or made_anywhere(util.addr(a) or 0) then return end
    local kind = KINDS[short_of(a)]
    if not kind then return end
    local owner, parent, owner2, wo, inst
    local p = game.player()
    pcall(function() owner = a:GetOwner() end)
    pcall(function() owner2 = owner:GetOwner() end)
    pcall(function() parent = a:GetAttachParentActor() end)
    pcall(function() wo = a.WeaponOwner end)
    pcall(function() inst = a:GetInstigator() end)
    local ours = util.same(owner, p) or util.same(parent, p) or util.same(owner2, p) or util.same(wo, p) or util.same(inst, p)
    -- The hotbar throw (BP_PlayerCharacter) spawns the throwable at Hand_R with no owner or instigator at all.
    if not ours and not util.valid(owner) and not util.valid(parent) and not util.valid(wo) and not util.valid(inst) then
        local l, pl = loc_of(a), nil
        pcall(function() pl = p:K2_GetActorLocation() end)
        ours = l ~= nil and pl ~= nil and util.dist(l, pl) <= OWN_REACH
    end
    if not ours then
        if diag_left > 0 then
            diag_left = diag_left - 1
            log.info(string.format("throwables: a %s began - not ours? owner %s, attached to %s", short_of(a),
                tostring(util.class_name(owner)), tostring(util.class_name(parent))))
        end
        return
    end
    local delay = 0
    pcall(function() delay = tonumber(a.ExplosionDelay) or 0 end)
    mine[util.addr(a) or 0] = { actor = a, cls = short_of(a), kind = kind, delay = delay }
end

local function send_tick(dt)
    send_in = send_in - dt
    local send_pos = send_in <= 0
    if send_pos then send_in = SEND_EVERY end
    for k, m in pairs(mine) do
        local a = m.actor
        local alive = util.valid(a)
        if alive then pcall(function() alive = not a:IsActorBeingDestroyed() end) end
        if not m.thrown then
            if not alive then mine[k] = nil
            else
                local parent
                pcall(function() parent = a:GetAttachParentActor() end)
                if not util.valid(parent) then
                    local l = loc_of(a)
                    if l then
                        counter = counter + 1
                        m.n, m.thrown, m.at, m.last = counter, true, 0.0, l
                        channel:send(string.format("S %d %s %s", m.n, m.cls, fmt(l)))
                        log.info("throwables: threw a " .. m.cls .. " - telling the other game")
                    end
                end
            end
        else
            m.at = m.at + dt
            if alive then
                local l = loc_of(a)
                if l then m.last = l end
            end
            if not m.gone_off then
                local off = not alive
                if m.kind == "fire" then
                    local mesh
                    pcall(function() mesh = a.StaticMesh end)
                    off = off or not util.valid(mesh)
                elseif m.kind == "fly" then off = false
                elseif m.delay > 0 and m.at >= m.delay then off = true end
                if off then
                    m.gone_off = true
                    channel:send(string.format("X %d %s", m.n, fmt(m.last)))
                elseif send_pos and alive then
                    channel:send(string.format("P %d %s", m.n, fmt(m.last)))
                end
            end
            if not alive then
                channel:send(string.format("E %d", m.n))
                mine[k] = nil
            end
        end
    end
end

local function noise(loc, range)
    local h = util.cdo(HEARING)
    local by = ghost.get() or game.player()
    if h and by then pcall(function() h:ReportNoiseEvent(by, loc, 1.0, by, range, FName("Noise")) end) end
end

local function go_off(cls, loc)
    local gs = util.cdo(GS)
    local ctx = game.player()
    if not (gs and ctx) then return end
    local kind = KINDS[cls]
    local rot = { Pitch = 0, Yaw = math.random() * 360, Roll = 0 }
    local down = { Pitch = -90, Yaw = math.random() * 360, Roll = 0 }
    local zero = { Pitch = 0, Yaw = 0, Roll = 0 }
    local function find(k) local o = StaticFindObject(FX[k]); return util.valid(o) and o or nil end
    if kind == "boom" then
        local s = 1.0 + math.random() * 0.25
        local fx, cue, burn = find("explosion"), find("boom_cue"), find("burn")
        if fx then pcall(function() gs:SpawnEmitterAtLocation(ctx, fx, loc, rot, { X = s, Y = s, Z = s }, true, 0, true) end) end
        if cue then pcall(function() gs:PlaySoundAtLocation(ctx, cue, loc, zero, 1.0, 1.0, 0.0, audio.attenuation_for(cue), nil, nil, nil) end) end
        if burn then pcall(function() gs:SpawnDecalAtLocation(ctx, burn, { X = 400, Y = 800, Z = 800 }, loc, down, 30.0) end) end
        noise(loc, 7500)
    elseif kind == "fire" then
        local fx, cue, burn = find("molotov"), find("fire_cue"), find("burn")
        local f = { ["until"] = now + FIRE_TIME }
        if fx then pcall(function() f.emitter = gs:SpawnEmitterAtLocation(ctx, fx, loc, rot, { X = 1, Y = 1, Z = 1 }, true, 0, true) end) end
        if cue then
            pcall(function() f.sound = gs:SpawnSoundAtLocation(ctx, cue, loc, zero, 1.0, 1.0, 0.0, audio.attenuation_for(cue), nil, true) end)
        end
        if burn then pcall(function() gs:SpawnDecalAtLocation(ctx, burn, { X = 400, Y = 1000, Z = 1000 }, loc, down, 30.0) end) end
        fires[#fires + 1] = f
        noise(loc, 1000)
    elseif kind == "noise" then
        local s = 0.1 + math.random() * 0.1
        local fx, cue = find("explosion"), find("firecracker")
        if fx then pcall(function() gs:SpawnEmitterAtLocation(ctx, fx, loc, rot, { X = s, Y = s, Z = s }, true, 0, true) end) end
        if cue then pcall(function() gs:PlaySoundAtLocation(ctx, cue, loc, zero, 1.0, 1.0, 0.0, audio.attenuation_for(cue), nil, nil, nil) end) end
        noise(loc, 15000)
    end
    log.info("throwables: the other player's " .. cls .. " went off")
end

local function remove_copy(n)
    local c = copies[n]
    copies[n] = nil
    if c and util.valid(c.actor) then
        made[util.addr(c.actor) or 0] = nil
        pcall(function() c.actor:K2_DestroyActor() end)
    end
end

local function make_copy(n, cls, loc)
    local uc = StaticFindObject(class_path(cls))
    if not util.valid(uc) then log.info("throwables: the other player threw a " .. cls .. " - not loaded here, not shown"); return end
    local a
    making = true
    local ok, err = pcall(function() a = game.world():SpawnActor(uc, loc, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
    making = false
    if not (ok and util.valid(a)) then log.warn("throwables: couldn't show the other player's " .. cls .. ": " .. tostring(err)); return end
    made[util.addr(a) or 0] = true
    pcall(function() a.Capsule:SetSimulatePhysics(false) end)
    pcall(function() a.Capsule:SetCollisionEnabled(0) end)
    pcall(function() a.StaticMesh:SetCollisionEnabled(0) end)
    pcall(function() a.ProjectileMovement:StopMovementImmediately() end)
    pcall(function() a.ProjectileMovement:Deactivate() end)
    pcall(function() a:SetActorEnableCollision(false) end)
    copies[n] = { actor = a, cls = cls, to = loc }
end

local function apply(p)
    local k = p:sub(1, 1)
    if k == "S" then
        local n, cls, x, y, z = p:match("^S (%d+) (%S+) (%S+) (%S+) (%S+)$")
        if n and KINDS[cls] then
            remove_copy(n)
            make_copy(n, cls, { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) })
        end
    elseif k == "P" then
        local n, x, y, z = p:match("^P (%d+) (%S+) (%S+) (%S+)$")
        local c = n and copies[n]
        if c then c.to = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } end
    elseif k == "X" then
        local n, x, y, z = p:match("^X (%d+) (%S+) (%S+) (%S+)$")
        local c = n and copies[n]
        if c then
            local loc = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
            if loc.X == 0 and loc.Y == 0 and loc.Z == 0 then loc = loc_of(c.actor) or c.to end
            go_off(c.cls, loc)
            if KINDS[c.cls] == "noise" then lures[n] = { loc = loc, next = now + LURE_EVERY, ["until"] = now + LURE_MAX } end
            remove_copy(n)
        end
    elseif k == "E" then
        local n = p:match("^E (%d+)$")
        if n then remove_copy(n); lures[n] = nil end
    end
end

local function follow(dt)
    local f = math.min(1.0, dt * 20)
    for n, c in pairs(copies) do
        if not util.valid(c.actor) then copies[n] = nil
        else
            local l = loc_of(c.actor)
            if l and c.to then
                local t = { X = l.X + (c.to.X - l.X) * f, Y = l.Y + (c.to.Y - l.Y) * f, Z = l.Z + (c.to.Z - l.Z) * f }
                pcall(function() util.move(c.actor, t, 0) end)
            end
        end
    end
    for i = #fires, 1, -1 do
        local fi = fires[i]
        if now >= fi["until"] then
            pcall(function() fi.emitter:Deactivate() end)
            pcall(function() fi.sound:Deactivate() end)
            table.remove(fires, i)
        end
    end
    for n, l in pairs(lures) do
        if now >= l["until"] then lures[n] = nil
        elseif now >= l.next then
            l.next = now + LURE_EVERY   -- (not l.next + 2: after a hitch, one call, not a burst catching up)
            noise(l.loc, 15000)
        end
    end
end

-- Explosive barrels (user 2026-11-10: "Explosions in general only seem visible for the player that's caused them"):
-- a barrel shot here blew up here only and stood whole on the other screen. Its Event_Explode (decompiled: once,
-- the fire, sound, zombie noise, scorch, blast damage, then gone) is told by place; the other game blows up its own
-- barrel standing there, so its blast, damage and loss match. One that is gone already (a chain) is left alone.
-- Land mines, the bandits' and settlements' turrets and the security cameras go the same way (decompiled 2026-12-29:
-- a mine's Event_Explode; a turret or camera without health runs "Turret Destroyed Effect", its blast, and is gone
-- 0.2 s later). Each was gone for the player who set it off only. Whoever joins later: rolled.lua.
local TURRET_ENDS = "Turret Destroyed Effect"
local function blast(name, path, fn) return { name = name, path = path, cls = path:match("%.([^%.]+)$"), fn = fn } end
local BLASTS = {
    B = blast("barrel", "/Game/Blueprints/Other/ExplosiveBarrel/BP_ExplosiveBarrelMaster.BP_ExplosiveBarrelMaster_C", "Event_Explode"),
    M = blast("mine", "/Game/Blueprints/Other/Objects/BP_Landmine.BP_Landmine_C", "Event_Explode"),
    T = blast("turret", "/Game/AI/BP_BanditTurret_AI.BP_BanditTurret_AI_C", TURRET_ENDS),
    G = blast("settlement turret", "/Game/AI/BP_SurvivorTurret_AI.BP_SurvivorTurret_AI_C", TURRET_ENDS),
    C = blast("camera", "/Game/AI/BP_SecurityCamera_AI.BP_SecurityCamera_AI_C", TURRET_ENDS),
}
-- (the camera has no BeginPlay of its own: re-walked, not hooked - as rolled.lua asks for them)
for k, b in pairs(BLASTS) do b.hooks = k ~= "C" and b.path or nil end
local BARREL_REACH, BARREL_WAIT = 150, 3.0
local barrels = { blowing = false, due = {}, sent = 0, blown = 0 }
-- addr -> when it was set off here by the other player's: a guest hears of one from the host and from the player who
-- did it, and a turret still stands for 0.2 s after its blast (one table for all links)
local went = peers.shared("blasts")
-- (both players in the same world? Till init says: no. A blast or a throw in another world is not this one's)
local same_world = function() return false end
local function on_barrel(a, code)
    if barrels.blowing or not same_world() or not util.valid(a) then return end
    -- (told after its own function ran: a mine and a camera are gone by then, kit 2026-12-29 - no blast was ever sent)
    local l = loc_of(a) or rolled.stood(a)
    if not l then return end
    channel:send(code .. " " .. fmt(l))
    barrels.sent = barrels.sent + 1
    log.info("throwables: a " .. BLASTS[code].name .. " blew up here - telling the other game")
end
local function blow_barrels()
    if #barrels.due == 0 then return end
    for a, t in pairs(went) do if os.clock() - t > BARREL_WAIT then went[a] = nil end end
    for i = #barrels.due, 1, -1 do
        local d = barrels.due[i]
        local kind = BLASTS[d.code]
        local list, walked = util.instances(kind.cls, kind.hooks)
        local best, best_d = nil, BARREL_REACH
        for _, b in ipairs(list or {}) do
            local gone = not util.valid(b) or went[util.addr(b) or 0] ~= nil
            if not gone then pcall(function() gone = b:IsActorBeingDestroyed() end) end
            local bl = not gone and loc_of(b)
            local dist = bl and util.dist(bl, d.loc)
            if dist and dist < best_d then best, best_d = b, dist end
        end
        if best then
            barrels.blowing = true
            went[util.addr(best) or 0] = os.clock()
            -- (no instigator: the game's is a controller, and the other player has none here)
            local ok, err = pcall(function() if d.code == "B" then best:Event_Explode(nil) else best[kind.fn](best) end end)
            barrels.blowing = false
            barrels.blown = barrels.blown + 1
            log.info("throwables: the other player's " .. kind.name .. " blew up" .. (ok and "" or (" - FAILED: " .. tostring(err))))
            table.remove(barrels.due, i)
        elseif walked or now > d["until"] then
            table.remove(barrels.due, i)
        end
    end
end

-- The zombie boss's rock (decompiled 2026-12-29): the boss spawns it at its own place and calls Launch(from, target). Only
-- something to see: no collision, no damage (it flies on through the ground). Bosses think on the host only, so the
-- others didn't see it. The host tells the throw, each guest's game makes the same one - and tells nobody: the flag is
-- one for all links. With one per link, the copy for the next guest told the rock on, and that one's the next, without
-- end (found by review: 3 players, never by a test with two).
local ROCK = "/Game/AI/Zombies/Boss/BP_ZombieBossRock.BP_ZombieBossRock_C"
local ROCK_REACH = 40000   -- cm from the player: farther off it isn't made
local rock = peers.shared("boss_rock")
local function vec_of(p)
    local v
    pcall(function() local q = p:get(); v = { X = q.X, Y = q.Y, Z = q.Z } end)
    return v
end
local function on_rock(self, _, target)
    if rock.making or not same_world() then return end
    local from, to = loc_of(self:get()), vec_of(target)
    if from and to then
        channel:send("K " .. fmt(from) .. " " .. fmt(to))
        log.info("throwables: a boss threw a rock - telling the other game")
    end
end
local rock_told = function(self, from, target) util.safe(on_rock, "throwables.rock", self, from, target) end
local function throw_rock(from, to)
    local me = loc_of(game.player())
    if not me or util.dist(me, from) > ROCK_REACH then return end
    local cls = util.find(ROCK)   -- (never loaded from here, L-014; a boss's copy brings it along)
    if not util.valid(cls) then return end
    rock.making = true
    local ok, err = pcall(function() game.world():SpawnActor(cls, from, util.rot(0, 0, 0)):Launch(from, to) end)
    rock.making = false
    log.info("throwables: the host's boss threw a rock" .. (ok and "" or (" - FAILED: " .. tostring(err))))
end

local hook_in = 0.0
local begin_fn = function(self) util.safe(function() on_begin(self:get()) end, "throwables.begin") end
for code, b in pairs(BLASTS) do
    b.hook = b.path .. ":" .. b.fn
    b.told = function(self) util.safe(function() on_barrel(self:get(), code) end, "throwables.barrel") end
end

function throwables.tick(dt)
    if not (cfg and cfg.mirror_throwables) then return end
    now = now + dt
    hook_in = hook_in - dt
    if hook_in <= 0 then
        hook_in = 1.0
        for cls in pairs(KINDS) do util.ensure_hook(class_path(cls) .. ":" .. (BEGIN[cls] or "ReceiveBeginPlay"), begin_fn) end
        for _, b in pairs(BLASTS) do util.ensure_hook(b.hook, b.told) end
        util.ensure_hook(ROCK .. ":Launch", rock_told)
    end
    local together = same_world()
    if together then util.safe(send_tick, "throwables.send", dt) end
    channel:pump(function(p)
        if not together then return end   -- (read and dropped: it happened in a world this game isn't in)
        local code, x, y, z = p:match("^([BMTGC]) (%S+) (%S+) (%S+)$")
        if x then
            local loc = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
            if loc.X and loc.Y and loc.Z then
                barrels.due[#barrels.due + 1] = { code = code, loc = loc, ["until"] = now + BARREL_WAIT }
            end
            return
        end
        local fx, fy, fz, tx, ty, tz = p:match("^K (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+)$")
        if fx then
            util.safe(throw_rock, "throwables.rock", { X = tonumber(fx), Y = tonumber(fy), Z = tonumber(fz) },
                { X = tonumber(tx), Y = tonumber(ty), Z = tonumber(tz) })
            return
        end
        util.safe(apply, "throwables.apply", p)
    end)
    util.safe(blow_barrels, "throwables.barrels")
    util.safe(follow, "throwables.follow", dt)
end

function throwables.status()
    local m, c = 0, 0
    for _ in pairs(mine) do m = m + 1 end
    for _ in pairs(copies) do c = c + 1 end
    local lu = 0
    for _ in pairs(lures) do lu = lu + 1 end
    return string.format("throwables: thrown %d, mine now %d | the other player's flying %d, fires %d, noise makers calling %d",
        counter, m, c, #fires, lu)
end

-- Respawn/reload: the old world's objects are freed - drop them without touching them.
local function forget_world() mine, copies, made, fires, lures = {}, {}, {}, {}, {} end
function throwables.init(c, sw) cfg = c; same_world = sw or same_world; game.on_world_reset(forget_world) end

return throwables
