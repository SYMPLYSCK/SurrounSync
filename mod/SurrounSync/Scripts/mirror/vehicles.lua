-- Cars: the same cars in both worlds, and the other player seen driving or riding along.

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local ghost = require("mirror.ghost")
local link = require("mirror.link")
local notify = require("mirror.notify")
local events = require("mirror.events")

local vehicles = {}

local MASTER = "/Game/Blueprints/Vehicles/BP_VehicleMaster.BP_VehicleMaster_C"
local TYPES = { "4x4Jeep", "APC", "Ambulance", "BigRig", "Buggy", "Charger", "DamagedSedan", "FlatbedTruck", "GolfCart",
                "Humvee", "Humvee2", "ModifiedPickupUtilityTruck", "PickupTruck", "RV", "SUV", "Sheriff", "SwatVan", "Truck",
                "PickupUtilityTruck", "Van" }
-- all 20 are direct children of BP_VehicleMaster (game files): one walk finds every type's cars. A type missing here
-- (Humvee2, new in game update 26303910) is never synced, and splits the walk into one per type: ~19 walks of ~18 ms
-- in a row right after a join (kit 2026-10-31: "BP_VehicleMaster_C has a child class outside its group")
local CAR_GROUP = "BP_VehicleMaster_C"
do
    local members = {}
    for i, t in ipairs(TYPES) do members[i] = "Vehicle_" .. t .. "_C" end
    util.instance_group(CAR_GROUP, members)
end
local SPAWNERS = { "BP_VehicleSpawner_C", "BP_VehicleUniqueSpawner_C" }
local SIT = "/Game/Character/Anims/Interaction/Chr_SitInCar_Montage.Chr_SitInCar_Montage"
local CLASS_EVERY = 1.0

local cfg, role, session
-- mate: a copy for another guest (peers.lua) - only their driving/riding, the cars list and states come from the host
local mate = false
local cars = {}
local alias, rev = {}, {}
local scan_age = math.huge
local in_world, entered_at = false, 0.0
local now, send_in, wake_in = 0.0, 0.0, 0.0
local driving = nil
local list_sent = nil
local peer = nil
local seated = false
local seated_as = nil
local ghost_collide_at = nil
local resend = false
local out_for = 0.0
local wake_at = {}
local riding = nil
local entered_with = nil
local ride_fix, ride_at, ride_seat = 0, -100.0, nil
local seated_seat = 0
local peer_rides = nil
-- seats: first come keeps its seat. seats.peer = the seat this copy's player announced ("R car seat");
-- seats.name = the car the local player rides in (host's name; main copy)
local seats = { peer = nil, name = nil }
local LIST_EVERY = 5.0
local list_at, applied_at = -100.0, -100.0
local PASSES = { 3, 10, 18 }
local host_cars, pass = nil, 0
local stats = { moved = 0, added = 0, removed = 0, spawners = 0 }

local apply_ride, seat_point, physics, seat_of, P
local function shared() return role == "host" or (session and session.in_world()) end
local KSL = "/Script/Engine.Default__KismetSystemLibrary"

-- Horn: the game's Horn (BP_VehicleMaster, decompiled) plays Cue_Horn at the car and reports a noise of 8500 there -
-- in the honker's game only. Each honk goes to the other game: it plays the horn at that car, and on the host its
-- zombies hear it (the guest's zombies are copies of the host's).
local HORN_CUE = "/Game/Audio/VehicleSounds/Sounds/Cue/Car/Cue_Horn.Cue_Horn"
local HORN_RANGE = 8500
local HEARING = "/Script/AIModule.Default__AISense_Hearing"
local GS = "/Script/Engine.Default__GameplayStatics"
local horns = nil   -- (made at the first tick: loot.lua requires this module for car names)
local horn_stats = { sent = 0, played = 0, wrecks = 0 }
local horn_hook_in = 0.0
-- SyncFX's wreck horns (a parked wreck honks when you walk up) are a noise for zombies too; SyncFX writes each one
-- here. A guest's zombies are the host's copies, so a guest sends its wrecks' honks on to the host.
local FX_NOISE = "ue4ss\\Mods\\SyncFX\\noise.txt"
local FX_POLL, FX_MAX_AGE = 0.5, 5
local fx_seen, fx_in = nil, 0.0
local function alive(a)
    if not util.valid(a) then return false end
    local ksl, ok, r = util.cdo(KSL), false, false
    if ksl then ok, r = pcall(function() return ksl:IsValid(a) end) end
    if not ok or r ~= true then return false end
    local dying = false
    pcall(function() dying = a:IsActorBeingDestroyed() == true end)
    return not dying
end
local function name_of(a) local n; pcall(function() n = util.fname(a) end); return n end
local new_car, car_hook_in = false, 0.0
-- A car made here only to show the other player's drive (its BeginPlay runs inside our SpawnActor) is theirs, not a
-- car of this world: never announced or listed as one. It was (report 2026-10-30, Realm: "a new car here - telling
-- the other game" in the same second as "made it"): the guest then made a second car of the copy of its own, and
-- players ended up seated in a car the other game had released or removed.
local making_copy = false
local copy_names = {}   -- name here -> true for those cars
local function on_car_begin(self)
    if role ~= "host" or not in_world or making_copy then return end
    local a
    pcall(function() a = self:get() end)
    if not alive(a) then return end
    local n = name_of(a)
    if n and not alive(cars[n]) then cars[n] = a; new_car = true; log.info("vehicles: a new car here (" .. n .. ") - telling the other game") end
end
local function class_path(a) return util.class_path(a) end
local master_cls = nil
local function is_car(a)
    if not util.valid(a) then return false end
    if not util.valid(master_cls) then master_cls = StaticFindObject(MASTER) end
    local yes = false
    if util.valid(master_cls) then pcall(function() yes = a:IsA(master_cls) == true end) end
    return yes
end

-- False until every car type has been walked once in this world (one type per frame).
local function scan()
    local fresh, ready = {}, true
    for _, t in ipairs(TYPES) do
        local list, walked = util.instances("Vehicle_" .. t .. "_C", MASTER, CAR_GROUP)
        if not walked then ready = false end
        for _, v in ipairs(list) do
            if alive(v) then
                local n = name_of(v)
                if n then fresh[n] = v end
            end
        end
    end
    if not ready then return false end
    cars = fresh
    scan_age = 0.0
    return true
end

local unknown = {}
local function car_named(name)
    local c = alias[name] or cars[name]
    if alive(c) then return c end
    -- a mate copy has no cars list: the host's name -> our car map lives in the main copy
    -- (a car the host spawned has another name here - the bots never sat down on the guest)
    if mate then
        local main = P().main("mirror.vehicles")
        if main ~= vehicles and main.car_named then
            c = main.car_named(name)
            if alive(c) then return c end
        end
    end
    if (unknown[name] or 0) > now then return nil end
    if scan_age > 5 then scan(); c = alias[name] or cars[name] end
    if not alive(c) then unknown[name] = now + 30; return nil end
    return c
end
vehicles.car_named = car_named
local function peer_name(car)
    local n = name_of(car)
    return n and (rev[n] or n) or nil
end
-- the host's name of a car (the same on both games for cars from the save; loot ids car trunks by it)
vehicles.peer_name_of = peer_name

local function transform(a)
    local l, r
    pcall(function() l = a:K2_GetActorLocation(); r = a:K2_GetActorRotation() end)
    return l, r
end
local function fmt(l, r) return string.format("%.1f %.1f %.1f %.2f %.2f %.2f", l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll) end
local function place_hard(car, l, r) pcall(function() car:K2_SetActorLocationAndRotation(l, r, false, {}, true) end) end
-- Never switch a car's physics off: once switched back on, the vehicle can't be driven.
-- (a module table: this file is near Lua's local-variable limit)
local idle_brake = {}      -- car address -> its IdleBrakeInput before following
local function follow_mode(car, on)
    pcall(function() car.VehicleMovementComponent:SetHandbrakeInput(not on) end)
    pcall(function() car.VehicleMovementComponent:SetBrakeInput(0) end)
    pcall(function() car.VehicleMovementComponent:SetThrottleInput(0) end)
    pcall(function() car.VehicleMovementComponent:SetSteeringInput(0) end)
    -- a car with no driver brakes its wheels when idle: they slid along instead of turning for the other
    -- players; while it follows a driver, they roll
    local a = util.addr(car) or 0
    pcall(function()
        local m = car.VehicleMovementComponent
        if on then
            if idle_brake[a] == nil then idle_brake[a] = m.IdleBrakeInput end
            m.IdleBrakeInput = 0.0
        elseif idle_brake[a] ~= nil then
            m.IdleBrakeInput = idle_brake[a]
            idle_brake[a] = nil
        end
    end)
    if not on then
        pcall(function() car.Mesh:SetPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false, FName("None")) end)
        pcall(function() car.Mesh:SetPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = 0 }, false, FName("None")) end)
    end
end

-- The car's HitBox runs zombies over; it is off while the other player drives it here (follow). The game turns it
-- back on only when the car comes back into its optimization range, never on getting in: left off, the car stayed a
-- wall to zombies for the next driver (user 2026-10-31: "after a while the zombies become brick walls to vehicles").
local function hitbox_on(car)
    if alive(car) then pcall(function() car.HitBoxCollision:SetGenerateOverlapEvents(true) end) end
end

local function state_of(car)
    local c, f, h = -1, -1, -1
    pcall(function() c = car.VehicleColor end)
    pcall(function() f = car.FuelComponent.CurrentFuel end)
    pcall(function() h = car.VehicleHealthComponent.CurrentHealth end)
    return string.format("%d %.1f %.1f", tonumber(c) or -1, tonumber(f) or -1, tonumber(h) or -1)
end
-- The game's gas can / repair kit also refresh what a player standing at the car sees: the car's own fuel and
-- repair widgets, and the HUD's Fuel/Health stats (Svr_UpdateFuel / Svr_UpdateEngine) - those are otherwise
-- only filled in when someone starts looking at or enters the car. The HUD stats are one panel for whatever
-- the player looks at, so they're refreshed only when this car is the one next to the player.
local NEXT_TO = 600
local function show_state(car, fuel_changed, health_changed)
    if fuel_changed then
        pcall(function()
            local w = car.FuelWidget:GetUserWidgetObject()
            w:UpdateFuel(car.FuelComponent.CurrentFuel, car.FuelComponent.MaxFuel)
        end)
    end
    if health_changed then
        pcall(function()
            local w = car.RepairWidget:GetUserWidgetObject()
            w:UpdateHealth(car.VehicleHealthComponent.CurrentHealth, car.VehicleHealthComponent.MaxHealth)
        end)
    end
    local near = false
    pcall(function()
        local pl, cl = game.player():K2_GetActorLocation(), car:K2_GetActorLocation()
        local d = util.dist(pl, cl)
        if d > NEXT_TO then return end
        near = true
        for _, other in pairs(cars) do
            if not util.same(other, car) and alive(other) and util.dist(pl, other:K2_GetActorLocation()) < d then near = false; return end
        end
    end)
    if not near then return end
    if fuel_changed then pcall(function() car:Svr_UpdateFuel(car.FuelComponent.CurrentFuel) end) end
    if health_changed then pcall(function() car:Svr_UpdateEngine(car.VehicleHealthComponent.CurrentHealth) end) end
end
local function set_state(car, c, f, h)
    c, f, h = tonumber(c), tonumber(f), tonumber(h)
    local fuel_changed, health_changed = false, false
    if c and c >= 0 then
        pcall(function()
            if car.VehicleColor ~= c then
                car.VehicleColor = c
                car.Mesh:SetMaterial(0, car.Colors[c + 1])
            end
        end)
    end
    -- Like the game's gas can: the fuel and the Empty flag together (Empty alone keeps a refuelled car dead).
    if f and f >= 0 then
        local before
        pcall(function() before = car.FuelComponent.CurrentFuel end)
        fuel_changed = math.abs((tonumber(before) or -1) - f) > 0.05
        pcall(function() car.FuelComponent.CurrentFuel = f end)
        pcall(function() car.FuelComponent.Empty = f <= 0 end)
    end
    if h and h >= 0 then
        local before
        pcall(function() before = car.VehicleHealthComponent.CurrentHealth end)
        before = tonumber(before) or 0
        if math.abs(before - h) > 0.05 then
            pcall(function() car.VehicleHealthComponent.CurrentHealth = h end)
            -- Like the repair kit / a wreck: engine back on above 0, off at 0; smoke and fire follow the health.
            if h > 0 and before <= 0 then pcall(function() car["EngineOn?"] = true end)
            elseif h <= 0 and before > 0 then pcall(function() car["EngineOn?"] = false end) end
            pcall(function() car:VehicleEngineFX(true) end)
            health_changed = true
        end
    end
    if fuel_changed or health_changed then show_state(car, fuel_changed, health_changed) end
end
local function fuel_health(car)
    local f, h
    pcall(function() f = car.FuelComponent.CurrentFuel end)
    pcall(function() h = car.VehicleHealthComponent.CurrentHealth end)
    return tonumber(f), tonumber(h)
end
-- The dashboard of the car this game's player sits in (its VehicleUI): the game fills it once on getting in and then
-- only through the fuel component's Vehicle, which its ExitVehicle clears, so it could stand still while the tank ran
-- dry (user 2026-11-10: a guest ran out of fuel with the gauge still showing some). Filled here from the fuel that
-- counts: this world's tank for the driver, the driver's tank for a passenger.
local dash = { in_ = 0.0, shown = nil, car = nil }
local DASH_EVERY = 0.5
local function dashboard(car, f)
    if not (car and f) then return end
    if not util.same(dash.car, car) then dash.car, dash.shown = car, nil end
    if dash.shown and math.abs(dash.shown - f) < 0.1 then return end
    pcall(function()
        local ui = car.VehicleUI
        if not util.valid(ui) then return end
        ui:UpdateFuel(f, car.FuelComponent.MaxFuel)
        dash.shown = f
    end)
end

local known_state, told, applied_state, waiting_state = {}, {}, {}, {}
-- Fuel/health/colour changes are watched on the cars near the player 4x a second (a refuel shows live on the
-- other screen); a slow round over all cars (~400) keeps that near set. It used to check 12 cars per 0.5 s
-- over all of them: a change at the car you stood at went out up to ~17 s later.
local STATE_NEAR, STATE_EVERY, SCAN_PER_TICK = 2500, 0.25, 40
local state_in, state_keys, state_idx, near_cars = 0.0, {}, 0, {}
local function remember_state(n, car) known_state[n] = state_of(car) end
local function watch_states(dt, busy)
    state_in = state_in - dt
    if state_in > 0 then return end
    state_in = STATE_EVERY
    local p = game.player()
    local pl = p and (function() local l; pcall(function() l = p:K2_GetActorLocation() end); return l end)()
    if not pl then return end
    if state_idx >= #state_keys then
        state_keys, state_idx = {}, 0
        for n in pairs(cars) do state_keys[#state_keys + 1] = n end
    end
    for _ = 1, SCAN_PER_TICK do
        state_idx = state_idx + 1
        local mine = state_keys[state_idx]
        if not mine then break end
        local car, l = cars[mine], nil
        if alive(car) then pcall(function() l = car:K2_GetActorLocation() end) end
        near_cars[mine] = (l and util.dist(l, pl) < STATE_NEAR) or nil
    end
    local changed = false
    for mine in pairs(near_cars) do
        local car = cars[mine]
        if not alive(car) then near_cars[mine] = nil
        elseif not busy(car) and not waiting_state[peer_name(car) or ""] then
            local n = peer_name(car)
            local st = state_of(car)
            if n and known_state[n] and known_state[n] ~= st then told[n], changed = st, true end
            if n then known_state[n] = st end
        end
    end
    if changed then
        local lines = {}
        for n, st in pairs(told) do lines[#lines + 1] = n .. " " .. st end
        table.sort(lines)
        link.put_blob("carstate", table.concat(lines, "\n"))
    end
end
-- A change that came while the car was driven (T10 audit 2026-10-31): the state comes once per change, so a refuel
-- just before the other player got in was dropped, and that player's state after the drive undid it on both screens.
-- It waits now and goes on what the car has after the drive: their colour, their fuel/health change added to mine
-- (taking their state outright would undo the drive).
local function merged(car, base, st)
    local c, f, h = st:match("^(%S+) (%S+) (%S+)$")
    local _, bf, bh = (base or ""):match("^(%S+) (%S+) (%S+)$")
    local mf, mh = fuel_health(car)
    local maxf, maxh
    pcall(function() maxf = tonumber(car.FuelComponent.MaxFuel) end)
    pcall(function() maxh = tonumber(car.VehicleHealthComponent.MaxHealth) end)
    local function add(mine, b, theirs, max)
        mine, b, theirs = tonumber(mine), tonumber(b), tonumber(theirs)
        if not (mine and b and theirs and mine >= 0 and b >= 0 and theirs >= 0) then return theirs end
        local v = math.max(0, mine + theirs - b)
        return max and max > 0 and math.min(v, max) or v
    end
    return c, add(mf, bf, f, maxf), add(mh, bh, h, maxh)
end
local function apply_states(body, busy, named)
    for line in (body or ""):gmatch("[^\n]+") do
        local n, st = line:match("^(%S+) (.+)$")
        if n and applied_state[n] ~= st then
            applied_state[n] = st
            local car = named(n)
            if car and not busy(car) then
                local c, f, h = st:match("^(%S+) (%S+) (%S+)$")
                set_state(car, c, f, h)
                remember_state(n, car)
                waiting_state[n] = nil
                log.info("vehicles: the other player changed " .. n .. " (colour/fuel/health " .. st .. ")")
            elseif car then
                waiting_state[n] = { st = st, base = waiting_state[n] and waiting_state[n].base or known_state[n] }
            end
        end
    end
    for n, w in pairs(waiting_state) do
        local car = named(n)
        if not car then waiting_state[n] = nil
        elseif not busy(car) then
            waiting_state[n] = nil
            local c, f, h = merged(car, w.base, w.st)
            set_state(car, c, f, h)
            -- known as their state: what the drive changed on top of it goes back to them
            known_state[n] = w.st
            log.info(string.format("vehicles: the other player changed %s while it was driven (%s) - applied after the drive",
                n, w.st))
        end
    end
end
physics = function(car, on)
    pcall(function() car.Mesh:SetSimulatePhysics(on) end)
    if on then
        pcall(function() car.Mesh:SetPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false, FName("None")) end)
        pcall(function() car.Mesh:SetPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = 0 }, false, FName("None")) end)
    end
end

local retired = {}
local UNDER_MAP = -500000
-- Extra cars are hidden and parked under the map, never destroyed - a half-destroyed car
-- crashed the game. Never saved either: a guest who takes over a Realm in place saves this world for real.
local function retire(car, n)
    retired[n] = true
    pcall(function() util.cdo("/Script/EasyMultiSave.Default__EMSFunctionLibrary"):SetActorSaveProperties(car, true, false, true, 0) end)
    physics(car, false)
    pcall(function() car:SetActorHiddenInGame(true) end)
    pcall(function() car:SetActorEnableCollision(false) end)
    pcall(function() car:SetActorTickEnabled(false) end)
    local l = transform(car)
    if l then place_hard(car, { X = l.X, Y = l.Y, Z = UNDER_MAP }, { Pitch = 0, Yaw = 0, Roll = 0 }) end
    retired[n] = true
end

local NEAR_M = 250
local frozen = {}
local function player_loc() local p = game.player(); return p and transform(p) end
local function place_when_near(car, l, r)
    local pl = player_loc()
    if pl and util.dist(pl, l) > NEAR_M * 100 then frozen[util.addr(car) or 0] = { car = car, l = l, r = r }
    else frozen[util.addr(car) or 0] = nil; place_hard(car, l, r) end
end
local pending = {}
local made_for_drive = {}
local EMS = "/Script/EasyMultiSave.Default__EMSFunctionLibrary"
local made_cars = {}   -- cars made here for the other player's drive (kept out of saves, removed when they leave)
-- the other player left: the cars made for their drives go (one this game's player sits in stays, unsaved)
local function remove_made_cars()
    for _, a in ipairs(made_cars) do
        if util.valid(a) and not (driving and util.same(a, driving)) then
            -- (a car's anim graph: destroyed once animation is on the game thread, animgate.lua)
            require("mirror.animgate").destroy(a, "vehicles.remove_made_cars")
            log.info("vehicles: removed a car made for the other player's drive")
        end
    end
    made_cars, copy_names = {}, {}
end
-- a Realm takeover in place (realmplay.promote): this world is the Realm's now, so a car made here for the old
-- host's drive is a real car of it - saved again like any other (the old host's world had it), never removed
function vehicles.keep_made_cars()
    local n = 0
    for _, a in ipairs(made_cars) do
        if util.valid(a) and pcall(function() util.cdo(EMS):SetActorSaveProperties(a, false, false, false, 0) end) then n = n + 1 end
    end
    made_cars, copy_names = {}, {}   -- (real cars of this world now: listed like any other)
    if n > 0 then log.info("vehicles: " .. n .. " car(s) made for the old host's drive belong to this world now") end
    return n
end
local parked = {}
local MIN_DELAY, MAX_DELAY = 0.08, 0.35
local function add_car(n, cp, l, r, sc, sf, sh)
    local pl = player_loc()
    if pl and util.dist(pl, l) > NEAR_M * 100 then
        pending[n] = { cp = cp, l = l, r = r, sc = sc, sf = sf, sh = sh }
        return
    end
    pending[n] = nil
    local cls = StaticFindObject(cp)
    if not util.valid(cls) then return end
    local a
    pcall(function() a = game.world():SpawnActor(cls, l, r) end)
    if not util.valid(a) then return end
    set_state(a, sc, sf, sh)
    local mine = name_of(a)
    alias[n], rev[mine or ""] = a, n
    if mine then cars[mine] = a end
    stats.added = stats.added + 1
end

local function wake_near()
    local pl = player_loc()
    if not pl then return end
    for k, w in pairs(frozen) do
        if not alive(w.car) then frozen[k] = nil
        elseif util.dist(pl, w.l) < NEAR_M * 100 then
            frozen[k] = nil
            place_hard(w.car, w.l, w.r)
        end
    end
    for n, c in pairs(pending) do
        if util.dist(pl, c.l) < NEAR_M * 100 then add_car(n, c.cp, c.l, c.r, c.sc, c.sf, c.sh) end
    end
end

local function stop_spawners()
    local n = 0
    for _, cls in ipairs(SPAWNERS) do
        for _, s in ipairs(util.instances(cls, "/Game/Blueprints/Vehicles/Spawner/" .. cls:gsub("_C$", "") .. "." .. cls)) do
            pcall(function() if s["SpawnerUsed?"] ~= true then s["SpawnerUsed?"] = true; n = n + 1 end end)
        end
    end
    stats.spawners = stats.spawners + n
    if n > 0 then log.info("vehicles: stopped " .. n .. " vehicle spawner(s) - the host's cars are the ones here") end
end

-- (cars bought from the trader, below)
local shop = { hook = "/Game/Inventory/Traders/Traders/BP_VehicleTraderSpawner.BP_VehicleTraderSpawner_C:SpawnVehicle",
               cars = "^/Game/Blueprints/Vehicles/[%w_/]+%.(Vehicle_[%w_]+_C)$", near = 2500, hook_in = 0.0,
               bought = {},    -- guest: name here -> the car, until the host's list has it
               pairs = {} }    -- host: name here -> this guest's name for it

local function host_list()
    local lines = {}
    for n, theirs in pairs(shop.pairs) do
        if alive(cars[n]) then lines[#lines + 1] = "=bought " .. n .. " " .. theirs end
    end
    for n, v in pairs(cars) do
        if alive(v) and not copy_names[n] then
            local l, r = transform(v)
            local cp = class_path(v)
            -- (a car retired while this game was a guest, still parked under the map after a Realm takeover)
            if l and cp and l.Z > UNDER_MAP / 2 then lines[#lines + 1] = n .. " " .. cp .. " " .. fmt(l, r) .. " " .. state_of(v) end
        end
    end
    table.sort(lines)
    return table.concat(lines, "\n")
end

-- A car bought from the vehicle trader (decompiled 2026-12-29): the button takes the money and has the map's one spawner
-- make the car, in the buyer's game only. A guest's car was no car of the host's world: the host's next list took it
-- away, and it was in no save. The guest tells the host, whose spawner makes one too; it is listed like any other car,
-- and the one already standing here becomes that car.
-- (after the game's function ran: the car stands there)
function shop.on_spawn(self, class)
    if role ~= "guest" or mate or not in_world then return end
    local at = transform(self:get())
    local cp = class:get():GetFullName():match("^%S+ (.+)$")
    local cn = cp and cp:match(shop.cars)
    local best, name, far
    for _, v in ipairs(cn and at and FindAllOf(cn) or {}) do
        local n = alive(v) and name_of(v)
        local l = n and not alive(cars[n]) and not rev[n] and not shop.bought[n] and transform(v)
        local d = l and util.dist(l, at)
        if d and d < shop.near and (not far or d < far) then best, name, far = v, n, d end
    end
    if not best then log.warn("vehicles: a car was bought (" .. tostring(cp) .. ") but isn't here"); return end
    shop.bought[name] = best
    shop.out:send("B " .. name .. " " .. cp)
    log.info("vehicles: bought a " .. cn .. " - telling the host")
end

-- The host's list names the pair ("=bought", its car, the buyer's name for it): the bought one stands for the host's from
-- now on. By name: by kind and place, two of the same kind bought at once were mixed up (review 2026-12-29).
function shop.take(body)
    for n, name in body:gmatch("=bought (%S+) (%S+)") do
        local car = shop.bought[name]
        shop.bought[name] = nil
        if alive(car) and not alive(alias[n]) then
            alias[n], rev[name], cars[name] = car, n, car
            log.info("vehicles: the car bought here is the host's " .. n .. " now")
        end
    end
end

-- host: this link's guest is gone, and its names for cars with it
function shop.forget_guest()
    for mine, name in pairs(shop.pairs) do
        if util.same(alias[name], cars[mine]) then alias[name] = nil end
    end
    shop.pairs = {}
end

function shop.make(p)
    if role ~= "host" then return end
    local n, cp = p:match("^B (%S+) (%S+)$")
    local cn = cp and cp:match(shop.cars)
    if not cn then return end
    local cls, spawner = StaticFindObject(cp), nil
    for _, s in ipairs(FindAllOf("BP_VehicleTraderSpawner_C") or {}) do
        if util.valid(s) and not s:GetFullName():find("Default__", 1, true) then spawner = s; break end
    end
    if not (spawner and util.valid(cls)) then log.warn("vehicles: a guest bought a " .. cn .. ", but it can't be made here"); return end
    local had = {}
    for _, v in ipairs(FindAllOf(cn) or {}) do had[name_of(v) or ""] = true end
    spawner:SpawnVehicle(cls)
    for _, v in ipairs(FindAllOf(cn) or {}) do
        local mine = alive(v) and name_of(v)
        if mine and not had[mine] then
            cars[mine], new_car, shop.pairs[mine] = v, true, n
            -- (their game calls it by its own name until the list with ours is there)
            if not alive(cars[n]) then alias[n] = v end
            log.info("vehicles: a guest bought a " .. cn .. " - here too (" .. mine .. ")")
            return
        end
    end
    log.warn("vehicles: a guest bought a " .. cn .. ", but the trader here made none")
end

shop.told = function(self, class) util.safe(shop.on_spawn, "vehicles.bought", self, class) end
function shop.tick(dt)
    if mate then return end
    shop.out = shop.out or events.reliable("carbuy")
    shop.hook_in = shop.hook_in - dt
    if role == "guest" and shop.hook_in <= 0 then shop.hook_in = 2.0; util.ensure_hook(shop.hook, shop.told) end
    shop.out:pump(function(p) util.safe(shop.make, "vehicles.make_bought", p) end)
end

local function apply_list(body)
    if not scan() then return false end
    shop.take(body)
    local want = {}
    for line in body:gmatch("[^\n]+") do
        util.pause()
        local n, cp, x, y, z, pi, ya, ro, sc, sf, sh = line:match("^(%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) ?(%S*) ?(%S*) ?(%S*)$")
        if n then
            want[n] = true
            local l = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
            local r = { Pitch = tonumber(pi), Yaw = tonumber(ya), Roll = tonumber(ro) }
            local c = alias[n] or (not shop.bought[n] and cars[n] or nil)
            if alive(c) then
                local busy = (peer and util.same(peer.car, c)) or util.same(c, driving) or vehicles.other_drives(c)
                if not busy then set_state(c, sc, sf, sh) end
                local cl = transform(c)
                if cl and util.dist(cl, l) > 100 and not busy then
                    place_when_near(c, l, r); stats.moved = stats.moved + 1
                end
            else
                add_car(n, cp, l, r, sc, sf, sh)
            end
        end
    end
    for n, c in pairs(cars) do
        if not want[n] and not rev[n] and not retired[n] and not shop.bought[n] and alive(c) and not util.same(c, driving) then
            retire(c, n)
            stats.removed = stats.removed + 1
        end
    end
    log.info(string.format("vehicles: the host's cars here (moved %d, added %d, removed %d so far)", stats.moved, stats.added, stats.removed))
end

local function send_drive(dt)
    local p = game.player()
    local parent
    pcall(function() parent = p:GetAttachParentActor() end)
    local car = is_car(parent) and parent or nil
    local mine_drives = car and vehicles.peer_drives(car)
    if car and (mine_drives or vehicles.other_drives(car)) then
        local nm = (mine_drives and peer and peer.name) or peer_name(car)
        if not util.same(riding, car) then
            riding, ride_fix, ride_seat, seats.name = car, 2, nil, nm
            -- got in together with someone who drives it (lower slot): no longer the driver, no "parked"
            if util.same(driving, car) then driving, entered_with, out_for = nil, nil, 0.0 end
            if mine_drives then
                log.info("vehicles: riding along in " .. tostring(nm))
                notify.show("Riding along - your friend is driving.", "info")
            end
        end
        -- the first free seat, kept while riding (only a lower slot that claimed it at the same time moves us)
        local s = seat_of(nm, P().my_slot())
        if s ~= ride_seat then
            ride_seat, ride_fix = s, 2
            link.put_blob("ride", "R " .. tostring(nm) .. " " .. s)
            log.info("vehicles: riding in " .. tostring(nm) .. ", seat " .. s)
        end
        if ride_fix > 0 and now - ride_at > 0.4 then
            ride_fix, ride_at = ride_fix - 1, now
            local pt = seat_point(car, s)
            if pt then pcall(function() p:K2_SetActorLocation(pt, false, {}, true) end) end
            -- this game's getting in started the car's fuel use as if we drove it: the driver's game spends it and
            -- its park brings what it used here, so the ride was spent twice in this world
            pcall(function() car.FuelComponent:StopSpendFuel() end)
        end
        return
    elseif car and util.same(riding, car) then
        -- The driver got out and we still sit in it: we stay a passenger. This game seats us in the driver's seat (it
        -- has only that one), and taking the car over swapped the roles - the driver came back as a passenger of a car
        -- following us, and their own throttle fought the follow (cars thrown airborne, player review 2026-10-31). It
        -- stands with its brakes on here until they come back; to drive, get out and in again.
        pcall(function()
            local m = car.VehicleMovementComponent
            m:SetThrottleInput(0)
            m:SetSteeringInput(0)
            m:SetHandbrakeInput(true)
        end)
        return
    elseif riding then
        riding, ride_seat, seats.name = nil, nil, nil
        link.put_blob("ride", "R -")
        log.info("vehicles: got out (passenger)")
    end
    if not car and driving then
        out_for = out_for + dt
        if out_for < 1.0 then car = driving end
    else out_for = 0.0 end
    if not util.same(car, driving) and (car or driving) then
        if driving and alive(driving) then
            local l, r = transform(driving)
            local n = peer_name(driving)
            if l and n then
                local f, h = fuel_health(driving)
                local used, lost = 0, 0
                if entered_with and f and h then
                    used = math.max(0, (entered_with.f or f) - f)
                    lost = math.max(0, (entered_with.h or h) - h)
                end
                link.put_blob("drive", "P " .. n .. " " .. fmt(l, r) .. " " .. state_of(driving)
                    .. string.format(" %.3f %.2f %.2f", now, used, lost))
                log.info(string.format("vehicles: parked %s (used %.1f fuel, lost %.1f health)", n, used, lost))
            end
            resend = true
        end
        driving = car
        entered_with = nil
        if car then
            local f, h = fuel_health(car)
            entered_with = { f = f, h = h }
            for i = #wake_at, 1, -1 do if util.same(wake_at[i].car, car) then table.remove(wake_at, i) end end
            frozen[util.addr(car) or 0] = nil
            hitbox_on(car)   -- (my game runs zombies over while I drive)
        end
        if car then log.info("vehicles: driving " .. tostring(peer_name(car)) .. " - the other game follows") end
    end
    if not driving then return end
    dash.in_ = dash.in_ - dt
    if dash.in_ <= 0 then dash.in_ = DASH_EVERY; dashboard(driving, (fuel_health(driving))) end
    -- The car's movement rides in the pose packets (vehicles.drive_line); this reliable copy, with the
    -- car's class, is only for a car the other game doesn't have yet.
    send_in = send_in - dt
    if send_in > 0 then return end
    send_in = CLASS_EVERY
    local line = vehicles.drive_line()
    if line then link.put_blob("drive", line .. " " .. (class_path(driving) or "-")) end
end

-- One sample of the car being driven, sent with every pose (unreliable, with the previous two).
function vehicles.drive_line()
    if not (in_world and driving and alive(driving)) then return nil end
    local l, r = transform(driving)
    local n = peer_name(driving)
    if not (l and n) then return nil end
    local v = { X = 0, Y = 0, Z = 0 }
    pcall(function() local vv = driving:GetVelocity(); v = { X = vv.X, Y = vv.Y, Z = vv.Z } end)
    local eng, lit = false, false
    pcall(function() eng = driving["EngineOn?"] == true end)
    pcall(function() lit = driving["LightsOn?"] == true end)
    local line = string.format("D %s %.0f %.0f %.0f %.1f %.1f %.1f %.0f %.0f %.0f %d %d %.3f", n, l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll,
        v.X, v.Y, v.Z, eng and 1 or 0, lit and 1 or 0, now)
    -- the driver's steering / throttle / brake: the other games turn and spin the wheels with them
    local st, th, br
    pcall(function()
        local m = driving.VehicleMovementComponent
        st, th, br = m.RawSteeringInput, m.RawThrottleInput, m.RawBrakeInput
    end)
    if type(st) == "number" and type(th) == "number" then
        line = line .. string.format(" I %.2f %.2f %.2f", st, th, type(br) == "number" and br or 0)
    end
    local towed
    pcall(function()
        if driving["TowingVehicle?"] == true then towed = driving.PhysicsConstraintComp:GetOwner() end
    end)
    if alive(towed) and not util.same(towed, driving) then
        local tl, tr = transform(towed)
        local tn = peer_name(towed)
        if tl and tn then line = line .. string.format(" T %s %.0f %.0f %.0f %.1f %.1f %.1f", tn, tl.X, tl.Y, tl.Z, tr.Pitch, tr.Yaw, tr.Roll) end
    end
    -- the driver's tank, for a passenger's dashboard (an older game reads past it)
    local f = fuel_health(driving)
    if f then line = line .. string.format(" F %.1f", f) end
    return line
end

-- Standing on a car, not in it: which car and where on it ("B <car> <forward> <right> <up> <yaw>"), sent with the pose
-- instead of a drive sample. The other games put the ghost on their own car with it: a world spot trailed a moving car
-- on the driver's screen by the pose delay plus the delay of our copy of the car (user 2026-11-02). An older game
-- reads it as a car sample of a kind it skips.
local function axes(a)
    local l, f, r, u, rot
    pcall(function()
        l, rot = a:K2_GetActorLocation(), a:K2_GetActorRotation()
        f, r, u = a:GetActorForwardVector(), a:GetActorRightVector(), a:GetActorUpVector()
    end)
    if l and rot and f and r and u then return l, f, r, u, rot end
end
function vehicles.base_line(p)
    if not (cfg and cfg.mirror_vehicles and in_world) then return nil end
    local car
    -- the property: GetMovementBase isn't callable here (a TrivialObject); on a roof it is the car's VehicleMesh (kit 2026-11-02)
    pcall(function() local b = p.BasedMovement.MovementBase; if b and b:IsValid() then car = b:GetOwner() end end)
    if not is_car(car) then return nil end
    local n = peer_name(car)
    local cl, f, r, u, cr = axes(car)
    local pl, yaw
    pcall(function() pl, yaw = p:K2_GetActorLocation(), p:K2_GetActorRotation().Yaw end)
    if not (n and cl and pl and yaw) then return nil end
    local dx, dy, dz = pl.X - cl.X, pl.Y - cl.Y, pl.Z - cl.Z
    return string.format("B %s %.1f %.1f %.1f %.1f", n, dx * f.X + dy * f.Y + dz * f.Z, dx * r.X + dy * r.Y + dz * r.Z,
        dx * u.X + dy * u.Y + dz * u.Z, yaw - cr.Yaw)
end

-- The world spot and yaw of a base (poseline.parse_base) on our copy of that car; nil when we don't have the car, or
-- ours is more than BASE_TRUST cm from where the other player stands (another car under that name: keep the world spot).
vehicles.BASE_TRUST = 2000
function vehicles.on_base(base, world)
    if not (base and in_world) then return nil end
    local car = car_named(base.name)
    if not alive(car) then return nil end
    local cl, f, r, u, cr = axes(car)
    if not cl then return nil end
    local l = { X = cl.X + f.X * base.X + r.X * base.Y + u.X * base.Z,
                Y = cl.Y + f.Y * base.X + r.Y * base.Y + u.Y * base.Z,
                Z = cl.Z + f.Z * base.X + r.Z * base.Y + u.Z * base.Z }
    if world and (l.X - world.X) ^ 2 + (l.Y - world.Y) ^ 2 + (l.Z - world.Z) ^ 2 > vehicles.BASE_TRUST ^ 2 then return nil end
    return l, cr.Yaw + base.yaw
end

-- Seats: 0 driver (the car's PlayerLocation), 1 front passenger (mirrored across the car), 2 and 3 the seats
-- behind them, 4 between those two, 5 between the front ones (a third row would stick out of most cars).
-- The game has only the driver's seat; the others are spots the mod puts people in.
local REAR = 95
-- seat -> how far across from the driver's side (1 the middle, 2 the other side), rows back
local SEATS = { [0] = { 0, 0 }, { 2, 0 }, { 0, 1 }, { 2, 1 }, { 1, 1 }, { 1, 0 } }
seat_point = function(car, seat)
    seat = (seat == true and 1) or tonumber(seat) or 0
    local across, back = table.unpack(SEATS[seat] or SEATS[1])
    local pt
    pcall(function()
        local t = car.PlayerLocation:K2_GetComponentToWorld()
        pt = { X = t.Translation.X, Y = t.Translation.Y, Z = t.Translation.Z }
        if across > 0 then
            local c, rv = car:K2_GetActorLocation(), car:GetActorRightVector()
            local d = across * ((pt.X - c.X) * rv.X + (pt.Y - c.Y) * rv.Y + (pt.Z - c.Z) * rv.Z)
            pt = { X = pt.X - d * rv.X, Y = pt.Y - d * rv.Y, Z = pt.Z - d * rv.Z }
        end
        if back > 0 then
            local fv, d = car:GetActorForwardVector(), back * REAR
            pt = { X = pt.X - d * fv.X, Y = pt.Y - d * fv.Y, Z = pt.Z - d * fv.Z }
        end
    end)
    return pt
end

local peers_mod
P = function() peers_mod = peers_mod or require("mirror.peers"); return peers_mod end
-- slot (host 0, guests 1-5) of the player this copy shows
function vehicles.player_slot() local t = link.tags(); return P().slot_of(t and t.out) end
-- name of the car this copy's player rides along in (nil = none)
function vehicles.rides_in() return peer_rides end

-- Passenger seat (1-5) of the player in `slot` riding car n: the riders in slot order, the same on every game.
seat_of = function(n, slot)
    local list, seen = {}, {}
    local function add(s, seat)
        if s and not seen[s] then seen[s] = true; list[#list + 1] = { s = s, seat = tonumber(seat) } end
    end
    -- (the local player counts in every copy - a mate copy has no riding of its own: bot in the guest's lap)
    local main = P().main("mirror.vehicles")
    local mn, ms = main.my_ride()
    if mn == n then add(P().my_slot(), ms) end
    P().each("mirror.vehicles", function(m)
        if m.rides_in and m.rides_in() == n then add(m.player_slot(), m.peer_seat and m.peer_seat()) end
    end)
    add(slot)
    table.sort(list, function(a, b) return a.s < b.s end)
    local taken, got = {}, {}
    for _, e in ipairs(list) do
        if e.seat and e.seat >= 1 and e.seat <= #SEATS and not taken[e.seat] then taken[e.seat], got[e.s] = true, e.seat end
    end
    for _, e in ipairs(list) do
        if not got[e.s] then
            for k = 1, #SEATS do if not taken[k] then taken[k], got[e.s] = true, k; break end end
            got[e.s] = got[e.s] or #SEATS
        end
    end
    return got[slot] or 1
end
function vehicles.my_ride() return seats.name, ride_seat end
function vehicles.my_car() return driving end
function vehicles.peer_seat() return seats.peer end

local function seat_ghost(car, seat)
    local g = ghost.get()
    if not (g and alive(car)) then return end
    seat = (seat == true and 1) or tonumber(seat) or 0
    -- moving seats: off the old one first
    if seated then pcall(function() g:K2_DetachFromActor(1, 1, 1) end) end
    -- collision off before the move: a body put into the seat with collision on pushes the car away
    pcall(function() g:SetActorEnableCollision(false) end)
    local pt = seat_point(car, seat)
    if pt then pcall(function() g:K2_SetActorLocationAndRotation(pt, car:K2_GetActorRotation(), false, {}, true) end) end
    pcall(function() g.CharacterMovement:SetMovementMode(0, 0) end)
    pcall(function() g:K2_AttachToActor(car, FName("None"), 1, 1, 1, true) end)
    local m = StaticFindObject(SIT)
    if util.valid(m) then pcall(function() g:PlayAnimMontage(m, 1.0, FName("None")) end) end
    ghost.set_seated(true)
    seated, seated_as, seated_seat = true, seat > 0 and "passenger" or "driver", seat
end
local function unseat_ghost()
    if not seated then return end
    seated = false
    ghost.set_seated(false)
    local g = ghost.get()
    if g then
        local car
        pcall(function() car = g:GetAttachParentActor() end)
        pcall(function() g:K2_DetachFromActor(1, 1, 1) end)
        pcall(function() g:StopAnimMontage(nil) end)
        if alive(car) then
            pcall(function()
                local d = car.Mesh:GetSocketLocation(FName(seated_as == "passenger" and "PassengerSide" or "DriverSide"))
                g:K2_SetActorLocation({ X = d.X, Y = d.Y, Z = d.Z + 20 }, false, {}, true)
            end)
        end
        ghost_collide_at = now + 0.5
    end
    seated_as = nil
end

-- The car's lights as the driver has them: LightsOn? and the intensity of every light in its Lights (the game's
-- switch sets LIT or 0; each car type's construction script fills Lights, the lights start at 0 with the flag off).
-- The switch lights a car only above 0 health (decompiled TurnOnOffLights), and this game's copy of a car the other
-- player drives keeps its own health meanwhile (damage here counts on it; the driver's number comes at the park): a
-- copy at 0 here stayed dark (user 2026-11-03: the host drives, the guest rides along, the lights look off). What
-- the switch didn't do is set here directly. Returns nil when they matched, else what was found.
local LIT = 50000.0
local function lights_match(car, lit)
    local on, level = nil, nil
    pcall(function() on = car["LightsOn?"] == true end)
    pcall(function() util.each(car.Lights, function(_, e) if level == nil then level = e:get().Intensity end end) end)
    level = tonumber(level)
    if on == lit and (level == nil or (level > 0) == lit) then return nil end
    pcall(function() util.each(car.Lights, function(_, e) e:get():SetIntensity(lit and LIT or 0) end) end)
    pcall(function() car["LightsOn?"] = lit end)
    local h
    pcall(function() h = car.VehicleHealthComponent.CurrentHealth end)
    return string.format("flag %s, intensity %s, health %s", tostring(on), tostring(level), tostring(h))
end

-- Lights the game's own way: TurnOnOffLights flips LightsOn? and sets the Lights' intensity (it never touches their
-- visibility). They used to be shown/hidden here (SetVisibility): the driver's own switch then lit hidden lights - the
-- other player saw them, the driver didn't (user 2026-10-29, both directions).
local function car_effects(car, eng, lit)
    pcall(function() if eng then car.EngineSound:Activate(false) else car.EngineSound:Deactivate() end end)
    -- (shown again: a car hidden by an older version gets its lights back)
    pcall(function() car.LightLeft:SetVisibility(true, true) end)
    pcall(function() car.LightRight:SetVisibility(true, true) end)
    if lit == nil then return end   -- (the driver got out: the lights stay as they were, like in their game)
    local on
    pcall(function() on = car["LightsOn?"] == true end)
    if on ~= nil and on ~= lit then pcall(function() car:TurnOnOffLights() end) end
    local was = lights_match(car, lit)
    if was then
        log.info("vehicles: the game's light switch didn't turn the other player's car " .. (lit and "on" or "off")
            .. " here (" .. was .. ") - set directly")
    end
end

local function release_peer_car(final_l, final_r)
    if not peer then return end
    local c = peer.car
    if alive(c) then
        if final_l then place_hard(c, final_l, final_r) end
        -- (we sit in it and stay a passenger (send_drive): brakes back on, it stands until they drive again)
        follow_mode(c, false)
        hitbox_on(c)
        car_effects(c, false, nil)
    end
    if peer.tow and alive(peer.tow.car) then follow_mode(peer.tow.car, false); hitbox_on(peer.tow.car) end
    unseat_ghost()
    peer = nil
end

local function apply_drive(body)
    local k, n, rest = body:match("^(%a) (%S+) (.*)$")
    if not k then return end
    local nums = {}
    for x in rest:gmatch("%S+") do nums[#nums + 1] = tonumber(x) end
    local l = { X = nums[1], Y = nums[2], Z = nums[3] }
    local r = { Pitch = nums[4], Yaw = nums[5], Roll = nums[6] }
    if k == "P" then
        if nums[10] then parked[n] = nums[10] end
        if driving and util.same(car_named(n), driving) then return end
        local pc = car_named(n)
        if pc then
            local f, h = nums[8], nums[9]
            -- Newer games send what the drive used: apply that to this world's numbers, never the
            -- driver's copy of them (a copy that was out of date would empty a refuelled car here).
            if nums[11] and nums[12] then
                local lf, lh = fuel_health(pc)
                if lf then f = math.max(0, lf - nums[11]) end
                if lh then h = math.max(0, lh - nums[12]) end
            end
            set_state(pc, nums[7], f, h)
            remember_state(n, pc)
        end
        if peer and peer.name == n then release_peer_car(l, r) else
            local c = car_named(n)
            if c then place_hard(c, l, r) end
        end
        resend = true
        log.info("vehicles: the other player parked " .. n)
        return
    end
    if k ~= "D" then return end
    local ts0 = nums[12]
    if parked[n] and ts0 and ts0 <= parked[n] then return end
    local mine = driving and car_named(n)
    if mine and util.same(mine, driving) then
        -- we both got into this car: the lower slot drives, the other rides along (send_drive switches)
        if vehicles.player_slot() > P().my_slot() then return end
        log.info("vehicles: " .. link.peer_name() .. " got into " .. n .. " too - they drive, I ride along")
    end
    if peer and peer.name ~= n then release_peer_car() end
    if not peer then
        local c = car_named(n)
        -- a third player's game: two others in this car - the lower slot's copy follows it
        if c and vehicles.other_drives(c, vehicles.player_slot()) then return end
        if not c then
            local cp = rest:match("(/%S+)$")
            if cp and not made_for_drive[n] then
                made_for_drive[n] = true
                pending[n] = nil
                local cls = StaticFindObject(cp)
                local a
                making_copy = true
                if util.valid(cls) then pcall(function() a = game.world():SpawnActor(cls, l, r) end) end
                making_copy = false
                if util.valid(a) then
                    local mine = name_of(a)
                    alias[n], rev[mine or ""] = a, n
                    if mine then cars[mine] = a; copy_names[mine] = true end
                    unknown[n] = nil
                    stats.added = stats.added + 1
                    -- only there to show the other player driving: never part of this world's saves, and gone when
                    -- they leave (it was saved into the host's world - cars the host never had, report 2026-10-29)
                    pcall(function() util.cdo(EMS):SetActorSaveProperties(a, true, false, true, 0) end)
                    made_cars[#made_cars + 1] = a
                    log.info("vehicles: the other player drives a car this game didn't have (" .. (cp:match("([%w_]+)$") or cp) .. ") - made it")
                    c = a
                else
                    log.warn("vehicles: the other player's car " .. n .. " isn't here and couldn't be made (" .. cp .. ")")
                end
            end
            if not c then return end
        end
        follow_mode(c, true)
        peer = { car = c, name = n }
        frozen[util.addr(c) or 0] = nil
        log.info("vehicles: the other player is driving " .. n)
    end
    peer.to = { loc = l, rot = r, vel = { X = nums[7] or 0, Y = nums[8] or 0, Z = nums[9] or 0 }, at = now }
    local ts = nums[12] or now
    local q = peer.samples or {}
    peer.samples = q
    local ist, ith, ibr = rest:match(" I (%S+) (%S+) (%S+)")
    peer.input = ist and { st = tonumber(ist) or 0, th = tonumber(ith) or 0, br = tonumber(ibr) or 0 } or nil
    if riding and util.same(riding, peer.car) then dashboard(peer.car, tonumber(rest:match(" F (%S+)"))) end
    local tn, tx, ty, tz, tp, tyw, tro = rest:match(" T (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)")
    local tow
    if tn then
        local tc = (peer.tow and peer.tow.name == tn) and peer.tow.car or car_named(tn)
        if tc and not util.same(tc, peer.car) then
            if not (peer.tow and util.same(peer.tow.car, tc)) then
                if peer.tow and alive(peer.tow.car) then follow_mode(peer.tow.car, false) end
                follow_mode(tc, true)
                frozen[util.addr(tc) or 0] = nil
                peer.tow = { car = tc, name = tn }
                log.info("vehicles: the other player tows " .. tn)
            end
            tow = { loc = { X = tonumber(tx), Y = tonumber(ty), Z = tonumber(tz) },
                    rot = { Pitch = tonumber(tp), Yaw = tonumber(tyw), Roll = tonumber(tro) } }
        end
    elseif peer.tow then
        if alive(peer.tow.car) then follow_mode(peer.tow.car, false) end
        log.info("vehicles: the other player unhooked " .. peer.tow.name)
        peer.tow = nil
    end
    if not q[#q] or ts > q[#q].t then
        q[#q + 1] = { t = ts, loc = l, rot = r, vel = peer.to.vel, tow = tow }
        stats.samples = (stats.samples or 0) + 1
        if #q > 40 then table.remove(q, 1) end
        local offs = peer.offs or {}
        peer.offs = offs
        offs[#offs + 1] = now - ts
        if #offs > 45 then table.remove(offs, 1) end
        local m = offs[1]
        for i = 2, #offs do if offs[i] < m then m = offs[i] end end
        peer.off = m
        -- Playback delay: how late samples arrive beyond the fastest one (90th percentile), plus a margin.
        local late = {}
        for i = 1, #offs do late[i] = offs[i] - m end
        table.sort(late)
        peer.delay = math.max(MIN_DELAY, math.min(MAX_DELAY, (late[math.ceil(#late * 0.9)] or 0) + 0.04))
    end
    local eng, lit = (nums[10] or 0) == 1, (nums[11] or 0) == 1
    if eng ~= peer.engine or lit ~= peer.lights then
        peer.engine, peer.lights = eng, lit
        car_effects(peer.car, eng, lit)
    end
    if not seated then seat_ghost(peer.car) end
end

apply_ride = function(body)
    local n, seat = body:match("^R (%S+)%s*(%d*)$")
    if not n then return end
    seats.peer = tonumber(seat)
    if n == "-" then
        seats.peer = nil
        if peer_rides then peer_rides = nil; unseat_ghost() end
        log.info("vehicles: the other player got out")
        return
    end
    local c = car_named(n)
    -- (the blob comes once: a mate copy keeps the ride and seats them when the car turns up)
    if not c then
        if mate and peer_rides ~= n then peer_rides = n; log.info("vehicles: the other player rides in " .. n .. " - not here yet") end
        return
    end
    if peer and peer.name == n then
        -- they were driving it and now ride along (someone with a lower slot got in): the driver's copy
        -- follows the car from now on - let go of it without parking it
        hitbox_on(c)
        if peer.tow then hitbox_on(peer.tow.car) end
        unseat_ghost(); peer = nil
    end
    peer_rides = n
    seat_ghost(c, seat_of(n, vehicles.player_slot()))
    log.info("vehicles: the other player rides along in " .. n)
end

local lerp, lerp_deg = util.lerp, util.lerp_angle
local function follow(dt)
    if not (peer and peer.samples and peer.off and alive(peer.car)) then return end
    if peer.to and now - peer.to.at > 5.0 then
        log.info("vehicles: no word from the other player's car for 5 s - released where it is")
        release_peer_car()
        return
    end
    local q = peer.samples
    local t = now - peer.off - (peer.delay or 0.15)
    local a, b
    for i = #q, 1, -1 do
        if q[i].t <= t then a, b = q[i], q[i + 1]; break end
    end
    local l, r, v, tl, tr
    if a and b then
        local f = (t - a.t) / math.max(b.t - a.t, 0.001)
        l = { X = lerp(a.loc.X, b.loc.X, f), Y = lerp(a.loc.Y, b.loc.Y, f), Z = lerp(a.loc.Z, b.loc.Z, f) }
        r = { Pitch = lerp_deg(a.rot.Pitch, b.rot.Pitch, f), Yaw = lerp_deg(a.rot.Yaw, b.rot.Yaw, f), Roll = lerp_deg(a.rot.Roll, b.rot.Roll, f) }
        v = { X = lerp(a.vel.X, b.vel.X, f), Y = lerp(a.vel.Y, b.vel.Y, f), Z = lerp(a.vel.Z, b.vel.Z, f) }
        if a.tow and b.tow then
            tl = { X = lerp(a.tow.loc.X, b.tow.loc.X, f), Y = lerp(a.tow.loc.Y, b.tow.loc.Y, f), Z = lerp(a.tow.loc.Z, b.tow.loc.Z, f) }
            tr = { Pitch = lerp_deg(a.tow.rot.Pitch, b.tow.rot.Pitch, f), Yaw = lerp_deg(a.tow.rot.Yaw, b.tow.rot.Yaw, f), Roll = lerp_deg(a.tow.rot.Roll, b.tow.rot.Roll, f) }
        elseif (b or a).tow then tl, tr = (b or a).tow.loc, (b or a).tow.rot end
    else
        local s0 = a or q[1]
        if not s0 then return end
        local ahead = math.max(0, math.min(t - s0.t, 0.3))
        l = { X = s0.loc.X + s0.vel.X * ahead, Y = s0.loc.Y + s0.vel.Y * ahead, Z = s0.loc.Z + s0.vel.Z * ahead }
        r, v = s0.rot, s0.vel
        if s0.tow then
            tl = { X = s0.tow.loc.X + s0.vel.X * ahead, Y = s0.tow.loc.Y + s0.vel.Y * ahead, Z = s0.tow.loc.Z + s0.vel.Z * ahead }
            tr = s0.tow.rot
        end
    end
    local car = peer.car
    -- The car's HitBox runs over AI for the LOCAL player (causer GetPlayerCharacter): only the driver's
    -- game may hit with it, or both games kill the zombie and both pay the XP. Getting in as a
    -- passenger turns it back on, so re-check every second.
    if not peer.hitbox_at or now - peer.hitbox_at > 1.0 then
        peer.hitbox_at = now
        pcall(function() car.HitBoxCollision:SetGenerateOverlapEvents(false) end)
        if peer.tow and alive(peer.tow.car) then pcall(function() peer.tow.car.HitBoxCollision:SetGenerateOverlapEvents(false) end) end
        -- (and its lights as the driver has them: something here changed them after they were set)
        local was = peer.lights ~= nil and lights_match(car, peer.lights)
        if was then
            log.every("vehicles.lights", 30, "vehicles: the other player's car had its lights " .. (peer.lights and "off" or "on")
                .. " here (" .. was .. (riding and ", riding in it" or "") .. ") - put back")
        end
    end
    if riding then
        pcall(function() car.VehicleMovementComponent:SetThrottleInput(0) end)
        pcall(function() car.VehicleMovementComponent:SetBrakeInput(0) end)
        pcall(function() car.VehicleMovementComponent:SetSteeringInput(0) end)
        pcall(function() car.VehicleMovementComponent:SetHandbrakeInput(false) end)
    end
    -- the driver's inputs: front wheels steer, wheels spin (the position is still set below each frame)
    local inp = peer.input
    if inp and not riding then
        pcall(function()
            local m = car.VehicleMovementComponent
            m:SetSteeringInput(inp.st)
            m:SetThrottleInput(inp.th)
            m:SetBrakeInput(inp.br)
            m:SetHandbrakeInput(false)
        end)
    end
    -- A teleport move, no encroachment check. K2_TeleportTo refused a car standing on the ground nearly every frame
    -- (kit 2026-11-02: 25k refusals, even to the spot it stood on, nothing overlapping), and the old way round it -
    -- collision off, teleport, collision on - every frame left the copy shaking (after a drive and stop it showed
    -- 0.6-1.75 m/s and a 5 degree roll while the driver's car stood still). A suspected part of the car fling,
    -- which was not reproduced (DBG-20261027-002).
    place_hard(car, l, r)
    pcall(function() car.Mesh:SetPhysicsLinearVelocity(v, false, FName("None")) end)
    pcall(function() car.Mesh:SetPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = 0 }, false, FName("None")) end)
    local tc = peer.tow and peer.tow.car
    if tl and tl.X and alive(tc) then
        local tok, tmoved = pcall(function() return tc:K2_TeleportTo(tl, tr) end)
        if not (tok and tmoved ~= false) then place_hard(tc, tl, tr) end
        pcall(function() tc.Mesh:SetPhysicsLinearVelocity(v, false, FName("None")) end)
        pcall(function() tc.Mesh:SetPhysicsAngularVelocityInDegrees({ X = 0, Y = 0, Z = 0 }, false, FName("None")) end)
    end
end

-- A sample of the car the other player drives, from their pose packets.
function vehicles.drive_sample(body)
    if not (cfg and cfg.mirror_vehicles and in_world) then return end
    util.safe(apply_drive, "vehicles.drive", body)
end

-- (only the car this game's player drives: Horn runs from the driver's input)
local function on_horn(self)
    local car = util.obj(self)
    if not (car and driving and util.same(car, driving)) then return end
    local l
    pcall(function() l = car:K2_GetActorLocation() end)
    if not l then return end
    horns:send(string.format("%.0f %.0f %.0f", l.X, l.Y, l.Z))
    horn_stats.sent = horn_stats.sent + 1
end
local horn_fn = function(self) util.safe(on_horn, "vehicles.horn", self) end

local function host_noise(loc, range)
    if role ~= "host" then return end
    local h, g = util.cdo(HEARING), ghost.get()
    if h and g then pcall(function() h:ReportNoiseEvent(g, loc, 1.0, g, range, FName("Noise")) end) end
end

local function play_horn(payload)
    local wreck = payload:sub(1, 2) == "N "
    local x, y, z, r
    if wreck then x, y, z, r = payload:match("^N (%S+) (%S+) (%S+) (%S+)$")
    else x, y, z = payload:match("^(%S+) (%S+) (%S+)$") end
    local loc = x and { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
    if not (loc and loc.X and loc.Y and loc.Z) then return end
    if wreck then
        -- (the guest's game played the honk; here only the zombies hear it)
        host_noise(loc, math.min(tonumber(r) or HORN_RANGE, HORN_RANGE))
        horn_stats.wrecks = horn_stats.wrecks + 1
        return
    end
    if peer and alive(peer.car) then pcall(function() loc = util.vec(peer.car:K2_GetActorLocation()) end) end
    local gs, cue, ctx = util.cdo(GS), util.find(HORN_CUE), game.player()
    if gs and cue and ctx then
        pcall(function() gs:PlaySoundAtLocation(ctx, cue, loc, { Pitch = 0, Yaw = 0, Roll = 0 }, 1.0, 1.0, 0.0, nil, nil, nil, nil) end)
    end
    host_noise(loc, HORN_RANGE)
    horn_stats.played = horn_stats.played + 1
end

-- guest: SyncFX's newest wreck honk, once, if it is fresh ("<time> <n> <x> <y> <z> <range>")
local function relay_wreck_honks(dt)
    fx_in = fx_in - dt
    if fx_in > 0 then return end
    fx_in = FX_POLL
    local f = io.open(FX_NOISE, "r")
    if not f then return end
    local line = f:read("l")
    f:close()
    if not line or line == fx_seen then return end
    fx_seen = line
    local t, x, y, z, r = line:match("^(%d+) %d+ (%S+) (%S+) (%S+) (%S+)")
    if not t or math.abs(os.time() - tonumber(t)) > FX_MAX_AGE then return end
    horns:send(string.format("N %s %s %s %s", x, y, z, r))
    horn_stats.sent = horn_stats.sent + 1
end

local function horn_tick(dt)
    horns = horns or events.new("horn", 8, 2)
    horn_hook_in = horn_hook_in - dt
    if horn_hook_in <= 0 then horn_hook_in = 2.0; util.ensure_hook(MASTER .. ":Horn", horn_fn) end
    if role == "guest" and not mate then relay_wreck_honks(dt) end
    horns:pump(function(p) util.safe(play_horn, "vehicles.play_horn", p) end)
end

function vehicles.tick(dt)
    if not (cfg and cfg.mirror_vehicles) then return end
    now = now + dt
    scan_age = scan_age + dt
    local inside = shared() and role ~= nil
    if inside ~= in_world then
        in_world, entered_at = inside, now
        list_sent, host_cars, pass = nil, nil, 0
        -- A fresh start (or a restart after a crash) isn't riding along: say so, or the other game
        -- keeps seating us from the last ride it heard about.
        if inside then riding, ride_seat, seats.name = nil, nil, nil; link.put_blob("ride", "R -") end
        if not inside then
            release_peer_car(); peer_rides = nil; unseat_ghost()
            alias, rev, driving, retired, frozen, unknown, wake_at, pending = {}, {}, nil, {}, {}, {}, {}, {}
            made_for_drive, parked, made_cars, copy_names = {}, {}, {}, {}
            shop.bought, shop.pairs = {}, {}
            known_state, told, applied_state, waiting_state = {}, {}, {}, {}
        end
    end
    if not in_world then return end
    util.safe(horn_tick, "vehicles.horn_tick", dt)
    util.safe(shop.tick, "vehicles.shop", dt)
    if role == "host" then
        local guest_here = session and session.guest_in_world and session.guest_in_world()
        if not guest_here and (peer or peer_rides) then
            release_peer_car(); peer_rides = nil; unseat_ghost()
            log.info("vehicles: the other player left - their car and seat let go")
        end
        if not guest_here and #made_cars > 0 then remove_made_cars() end
        if not guest_here and next(shop.pairs) then shop.forget_guest() end
        if guest_here then
            car_hook_in = car_hook_in - dt
            if car_hook_in <= 0 then car_hook_in = 2.0; util.ensure_hook(MASTER .. ":ReceiveBeginPlay", on_car_begin) end
            if new_car and list_sent ~= nil and now - list_at >= 2.0 then
                new_car, list_at = false, now
                local body = host_list()
                if body ~= list_sent then list_sent = body; link.put_blob("cars", body) end
            end
            if (list_sent == nil or (resend and now - list_at >= LIST_EVERY)) and not util.job_running("vehicles.hostlist") then
                resend, list_at = false, now
                util.job("vehicles.hostlist", function()
                    if not scan() then resend = true; return end
                    local body = host_list()
                    if body ~= list_sent then list_sent = body; link.put_blob("cars", body) end
                end)
            end
        else list_sent = nil end
    else
        local body = link.get_blob("cars")
        if body then host_cars, pass = body, (host_cars and #PASSES - 1 or 0) end
        local due = PASSES[pass + 1]
        if host_cars and due and now - entered_at >= due and now - applied_at >= (pass == 0 and LIST_EVERY or 0)
                and not util.job_running("vehicles.list") then
            applied_at = now
            pass = pass + 1
            local b = host_cars
            util.job("vehicles.list", function()
                util.safe(stop_spawners, "vehicles.spawners")
                local ok, done = util.safe(apply_list, "vehicles.list", b)
                if ok and done == false then pass, applied_at = pass - 1, -100.0 end
            end)
        end
    end
    for i = #wake_at, 1, -1 do
        local w = wake_at[i]
        if now >= w.at then
            table.remove(wake_at, i)
            if alive(w.car) and not (peer and util.same(peer.car, w.car)) then follow_mode(w.car, false) end
        end
    end
    wake_in = wake_in - dt
    if wake_in <= 0 then wake_in = 1.0; util.safe(wake_near, "vehicles.wake") end
    util.safe(send_drive, "vehicles.send", dt)
    local rb = link.get_blob("ride")
    if rb then util.safe(apply_ride, "vehicles.ride", rb) end
    local d = link.get_blob("drive")
    if d then util.safe(apply_drive, "vehicles.drive", d) end
    util.safe(follow, "vehicles.follow", dt)
    if mate then
        local g = ghost.get()
        if g and seated and peer_rides and not peer then
            -- someone else got in or out: riders keep their seats, newcomers take free ones
            local c, want = car_named(peer_rides), seat_of(peer_rides, vehicles.player_slot())
            if c and want ~= seated_seat then seat_ghost(c, want) end
        end
        if not g and seated then seated, seated_as = false, nil; ghost.set_seated(false)
        elseif g and not seated then
            if peer and alive(peer.car) then seat_ghost(peer.car, false)
            elseif peer_rides then local c = car_named(peer_rides); if c then seat_ghost(c, seat_of(peer_rides, vehicles.player_slot())) end end
        end
        return
    end
    local function busy(c)
        return util.same(c, driving) or vehicles.peer_drives(c) or vehicles.other_drives(c)
    end
    if ghost.get() then util.safe(watch_states, "vehicles.states", dt, busy) end
    local cs = link.get_blob("carstate")
    if cs or next(waiting_state) then util.safe(apply_states, "vehicles.carstate", cs, busy, car_named) end
    if ghost_collide_at and now >= ghost_collide_at then
        ghost_collide_at = nil
        local g0 = ghost.get()
        if g0 and not seated then
            pcall(function() g0:SetActorEnableCollision(true) end)
            pcall(function() g0.CharacterMovement:SetMovementMode(1, 0) end)
        end
    end
    local g = ghost.get()
    if g and seated and peer_rides and not peer then
        -- someone else got in or out: riders keep their seats, newcomers take free ones
        local c, want = car_named(peer_rides), seat_of(peer_rides, vehicles.player_slot())
        if c and want ~= seated_seat then seat_ghost(c, want) end
    end
    if not g and seated then seated, seated_as = false, nil; ghost.set_seated(false)
    elseif g and not seated then
        if peer and alive(peer.car) then seat_ghost(peer.car, false)
        elseif peer_rides then local c = car_named(peer_rides); if c then seat_ghost(c, seat_of(peer_rides, vehicles.player_slot())) end end
    end
end

-- Is the player of this copy driving (or towing) car c?
function vehicles.peer_drives(c)
    return (peer and (util.same(c, peer.car) or (peer.tow and util.same(c, peer.tow.car)))) or false
end

-- 4 players: is another player's copy of this module driving car c? (its moves come from them, not the host's list)
-- below_slot: only copies whose player has a lower slot count
function vehicles.other_drives(c, below_slot)
    local hit = false
    P().each("mirror.vehicles", function(m)
        if not hit and m ~= vehicles and m.peer_drives and m.peer_drives(c)
                and (not below_slot or m.player_slot() < below_slot) then hit = true end
    end)
    return hit
end

-- Why a player can't be teleported right now (nil = not in or towing a car).
function vehicles.busy()
    if driving then return "you are in a vehicle - get out first" end
    if riding then return "you are riding in a vehicle - get out first" end
    if peer then return "the other player is driving - wait until they park" end
    if peer_rides then return "the other player is riding in your car" end
    return nil
end

function vehicles.status()
    return string.format("vehicles: car updates received %d | driving %s | the other player's car %s | cars moved %d, added %d, removed %d, spawners stopped %d | horns sent %d, played %d, wreck honks heard %d",
        stats.samples or 0, driving and tostring(peer_name(driving)) or "-", peer and peer.name or "-", stats.moved, stats.added, stats.removed, stats.spawners,
        horn_stats.sent, horn_stats.played, horn_stats.wrecks)
end

-- The old world's cars are gone (respawn/reload): drop them, keep what the other game told us.
local function forget_world()
    cars, alias, rev, retired, frozen, unknown, wake_at, pending = {}, {}, {}, {}, {}, {}, {}, {}
    made_for_drive, parked, known_state, near_cars, state_keys, state_idx = {}, {}, {}, {}, {}, 0
    made_cars, copy_names, shop.bought, shop.pairs = {}, {}, {}, {}
    driving, riding, entered_with, peer, master_cls = nil, nil, nil, nil, nil
    seated, seated_as, ghost_collide_at = false, nil, nil
    scan_age, list_sent, pass, entered_at, applied_at = math.huge, nil, 0, now, -100.0
    state_keys, state_idx = {}, 0
end

function vehicles.init(c, r, s, is_mate)
    cfg, role, session, mate = c, r, s, is_mate == true
    game.on_world_reset(forget_world)
end

return vehicles
