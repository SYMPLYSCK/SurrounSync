-- Main co-op loop: sends our position, shows the other player, and runs the sync modules.

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local ghost = require("mirror.ghost")
local track = require("mirror.track")
local link = require("mirror.link")
local save_guard = require("mirror.save_guard")
local keepalive = require("mirror.keepalive")
local look = require("mirror.look")
local session = require("mirror.session")
local invdiag = require("mirror.invdiag")
local anim = require("mirror.anim")
local zombies = require("mirror.zombies")
local fire = require("mirror.fire")
local drops = require("mirror.drops")
local notify = require("mirror.notify")
local world = require("mirror.world")
local doors = require("mirror.doors")
local infest = require("mirror.infest")
local horde = require("mirror.horde")
local split = require("mirror.split")
local power = require("mirror.power")
local audio = require("mirror.audio")
local loot = require("mirror.loot")
local looted = require("mirror.looted")
local builds = require("mirror.builds")
local pings = require("mirror.pings")
local lights = require("mirror.lights")
local tactical = require("mirror.tactical")
local throwables = require("mirror.throwables")
local nuke = require("mirror.nuke")
local debugmenu = require("mirror.debugmenu")
local vehicles = require("mirror.vehicles")
local group = require("mirror.group")
local harvest = require("mirror.harvest")
local corpses = require("mirror.corpses")
local deathbags = require("mirror.deathbags")
local nametag = require("mirror.nametag")
local netq = require("mirror.netq")
local clockmap = require("mirror.clockmap")
local posepack = require("mirror.posepack")
local chat = require("mirror.chat")
local teleport = require("mirror.teleport")
local compat = require("mirror.compat")
local voice = require("mirror.voice")
local pvp = require("mirror.pvp")
local downed = require("mirror.downed")
local treat = require("mirror.treat")
local glider = require("mirror.glider")
local perf = require("mirror.perf")
local crumb = require("mirror.crumb")
local devtest = require("mirror.devtest")
local peers = require("mirror.peers")
local away = require("mirror.away")

local phase1 = {}

local PROTOCOL = require("mirror.version").PROTOCOL

local cfg, role
-- mate: another guest, seen from a guest (peers.lua) - only the modules that show that player run here,
-- the world is the host link's; tags: this instance's file names (nil = the normal two-player link)
local mate, tags = false, nil
local now = 0.0
local peer_protocol = nil
local peer_build = nil
-- Steam build of this game install (the appmanifest in steamapps, five folders above Win64); nil if not found
local function game_build()
    local f = io.open("../../../../../appmanifest_1645820.acf", "r")
    if not f then return nil end
    local text = f:read("*a") or ""
    f:close()
    return text:match('"buildid"%s+"(%d+)"')
end
local my_build = game_build()
local quiet_logged = false
local hello_missing_logged = false
local my_dead = nil
local deaths, peer_death, death_told = 0, nil, false
local peer_dead = false
local revived_at = nil

function phase1.peer_dead() return peer_dead end
-- seconds since the other player came back alive (math.huge: not since this link started)
function phase1.revived_age() return revived_at and (now - revived_at) or math.huge end
local connected = false
local seq = 0
local send_in = 0.0
local remote = nil
local last_rx = -math.huge
local first_rx = nil
local rx_count, status_in = 0, 0.0
local ghost_kind
local look_in = 0.0
local my_look = nil
local peer_look = nil
local applied_to = nil
local look_dirty = false
local look_retry = nil
local LOOK_BUDGET = 0.006
local dump_look_in = nil
local look_anims, look_combat, look_fast_until = 0, nil, 0.0

-- My own pose, the same for every other player: the main link reads it and each link sends it with its own clock (every
-- link read it for itself: 0.3 ms a frame on a host of 6, kit 2026-12-29). n: how often it was read.
local my_pose = peers.shared and peers.shared("my_pose", { n = 0 }) or { n = 0 }
local my_pose_sent = 0
local my_combat = nil
local function aim_fields(player)
    local combat, ads, hip, melee, pitch = 0, false, false, false, 0.0
    pcall(function() combat = player.Mesh:GetAnimInstance().BlendSpaceInt or 0 end)
    my_pose.combat = combat
    pcall(function() ads = player["IsADS?"] == true end)
    pcall(function() hip = player["HipFire?"] == true end)
    pcall(function() melee = player["InMeleeStance?"] == true end)
    local view_yaw = 0
    pcall(function()
        local cr = game.controller():GetControlRotation()
        pitch, view_yaw = cr.Pitch, cr.Yaw
        if pitch > 180 then pitch = pitch - 360 end
    end)
    local lh = { X = -32.5, Y = -10.0, Z = -2.5 }
    pcall(function() lh = util.vec(player.LeftHandLoc) end)
    local hy, hr = 0, 0
    pcall(function()
        local h = player.Mesh:GetAnimInstance().HeadRotation
        hy, hr = h.Yaw, h.Roll
    end)
    return string.format(" %d %d %d %d %.1f %.2f %.2f %.2f %.1f %.1f %.1f", combat, ads and 1 or 0, hip and 1 or 0,
        melee and 1 or 0, pitch, lh.X, lh.Y, lh.Z, hy, hr, view_yaw)
end

local poseline = require("mirror.poseline")

local function move_fields(player)
    local walk, crouch, stam = 0, 0, 100
    pcall(function() walk = player.CharacterMovement.MaxWalkSpeed end)
    pcall(function() crouch = player.CharacterMovement.MaxWalkSpeedCrouched end)
    pcall(function()
        local sc = player.StaminaComponent
        if sc.MaxStamina > 0 then stam = sc.CurrentStamina * 100 / sc.MaxStamina end
    end)
    -- leaning (BP_PlayerCharacter Lean + LeanLeft?/LeanRight?, read by its AnimBP): "<lean>,<1 left|2 right|0>"
    local lean, side = 0.0, 0
    pcall(function() lean = tonumber(player.Lean) or 0.0 end)
    pcall(function() if player["LeanLeft?"] == true then side = 1 elseif player["LeanRight?"] == true then side = 2 end end)
    return string.format(" %.0f %.0f %.0f", walk, crouch, stam), string.format("%.2f,%d", lean, side)
end

local pose_clock = clockmap.new(0.05, 0.25, 0.15)
local pose_gaps = { seq = nil, got = 0, skipped = 0 }

local pose_out = posepack.new(2)

-- Standing on a car (the newest pose's base, vehicles.base_line): the ghost is pinned to that spot on our own copy of
-- the car, where it stands for whoever drives it here; the world spot trails a moving car by the pose and car delays
-- (user 2026-11-02). The newest spot, not a played-back one: nothing to wait for, it moves with our car.
local car_view, car_mt = {}, {}
local function on_car(pose)
    local n = remote:newest()
    local base = n and n.base
    if not (pose and base) then return pose end
    local l, yaw = vehicles.on_base(base, pose.loc)
    if not l then return pose end
    car_mt.__index = pose
    car_view.loc, car_view.yaw = l, yaw
    return setmetatable(car_view, car_mt)
end
local function sample(player)
    my_pose.n, my_pose.head = my_pose.n + 1, nil
    pcall(function()
        local l, r, v = player:K2_GetActorLocation(), player:K2_GetActorRotation(), player:GetVelocity()
        local head = string.format("%.1f %.1f %.1f %.1f %.1f %.1f %.1f %d",
            l.X, l.Y, l.Z, r.Yaw, v.X, v.Y, v.Z, poseline.flags(player)) .. aim_fields(player)
        local move, lean = move_fields(player)
        my_pose.head, my_pose.lean = head .. move, lean
    end)
end

local function status()
    local gl, pl = ghost.location(), nil
    pcall(function() pl = util.vec(game.player():K2_GetActorLocation()) end)
    local age = now - last_rx
    log.info("phase1: link " .. link.status())
    if mate then
        log.info(string.format("phase1[mate %s]: rx %.1f/s, last %.2fs ago, they're %s | ghost %s%s | %s | %s", link.peer_name(),
            rx_count / cfg.phase1.status_interval, age, tostring(phase1.peer_where()), ghost.exists() and ghost.kind() or "none",
            (gl and pl) and string.format(" %.0f m from you", util.dist(gl, pl) / 100) or "", fire.status(), pvp.status()))
        rx_count = 0
        return
    end
    local q = netq.status()
    local late, shown = pose_clock:report()
    local lost = pose_gaps.got + pose_gaps.skipped > 0 and (100 * pose_gaps.skipped / (pose_gaps.got + pose_gaps.skipped)) or 0
    log.info(string.format("phase1: net round trip %s, poses %d/s (%.0f%% skipped, %d recovered), late avg %.0f ms, shown %.0f ms behind%s",
        q.rtt and string.format("%.0f ms", q.rtt) or "?", math.floor(pose_gaps.got / cfg.phase1.status_interval + 0.5), lost,
        pose_gaps.recovered or 0, late, shown, zombies.net_report and (" | zombies " .. zombies.net_report()) or ""))
    pose_gaps.got, pose_gaps.skipped, pose_gaps.recovered = 0, 0, 0
    log.info(string.format("phase1[%s]: rx %.1f/s, last %.2fs ago | ghost %s%s",
        role, rx_count / cfg.phase1.status_interval, age,
        ghost.exists() and ghost.kind() or "none",
        ((gl and pl) and string.format(" %.0f m from you", util.dist(gl, pl) / 100) or "")
        .. " | zombies: " .. zombies.status() .. " | " .. fire.status() .. " | " .. drops.status() .. " | " .. world.status() .. " | " .. require("mirror.camps").status() .. " | " .. require("mirror.airdrops").status() .. " | " .. require("mirror.prefabs").status() .. " | " .. require("mirror.rolled").status() .. " | " .. require("mirror.places").status() .. " | " .. doors.status() .. " | " .. infest.status() .. " | " .. horde.status() .. " | " .. split.status() .. " | " .. power.status() .. " | " .. require("mirror.towing").status() .. " | " .. require("mirror.startgps").status() .. " | " .. audio.status() .. " | " .. loot.status() .. " | " .. looted.status() .. " | " .. downed.status() .. " | " .. glider.status() .. " | " .. builds.status() .. " | " .. pings.status() .. " | " ..corpses.status() .. " | " .. deathbags.status() .. " | " .. tactical.status() .. " | " .. throwables.status() .. " | " .. vehicles.status() .. " | " .. harvest.status() .. " | " .. pvp.status() .. " | " .. require("mirror.personalspace").status() .. " | " .. require("mirror.dogs").status() .. " | " .. require("mirror.itemclean").status() .. " | " .. require("mirror.bodycap").status() .. " | find misses " .. util.find_misses))
    rx_count = 0
end

local my_where, peer_where = nil, nil
local guest_gone_t = nil
local time_check_in = 0.0
local guest_announced = false
-- "X's game closed" was shown: the link's own timeout a moment later is no news (live 2026-10-30 16:08:26 then
-- 16:08:46: a guest who quit got both, the second as a red "Lost connection")
local guest_closed = false
local function busy_where(w) return w == "loading" or w == "arriving" or w == "leaving" end
local function same_world()
    if mate then return session.in_world() and peer_where == "joined" end
    if role == "guest" then return session.in_world() end
    return peer_where == "joined"
end
function phase1.same_world() return same_world() end

-- Crash steps between pose and save_guard, tagged per link: a guest froze for 48 s with "pose" as the last step,
-- which fit both the main link's and another guest's tick (reports 20261027-204548/204621).
local steps = {}
local function step(name)
    local s = steps[name]
    if not s then s = "p1 " .. name .. (tags and (" " .. tags.out) or ""); steps[name] = s end
    crumb.at(s)
    if not tags then perf.glue(name) end
end

-- this link's sleeping systems (perf.naps; keepalive, camps, airdrops, prefabs, rolled, voice); arriving in or leaving a
-- world wakes them all (the guests' settle timers count only in-world time)
local naps, naps_world = perf.naps(), nil
local function napped(name, ctx, fn, dt) naps.run(name, dt, util.safe, fn, ctx) end
local function wake_naps() naps.wake() end

-- Host of 3 and more: a copy for another guest runs the systems that watch for a change and pass messages on every other
-- frame, half of the copies on one frame and half on the next; what is seen to move, items, shots and answers to a key
-- stay on every frame. Gives whether it's this copy's frame and the time since its last one.
local frames, slept = nil, 0.0
local function other_frame(dt, now_too)
    if not tags then return true, dt end
    frames, slept = (frames or tonumber(tags.out:match("%d+$")) or 0) + 1, slept + dt
    if frames % 2 == 1 and not now_too then return false, 0.0 end
    local s = slept
    slept = 0.0
    return true, s
end

local started = false
local cur_peer = nil
function phase1.started() return started and role or nil end
local bye_seen = nil
local opened_at = nil          -- os.time() when this link opened (phase1.init)
local function read_dead(p) return p["PlayerDead?"] == true end
local function on_tick(dt)
    if not started then return end
    if not tags then perf.run("peers", peers.tick, dt) end   -- (the perf frame is game.lua's, around every handler)
    now = now + dt
    perf.run("link", util.safe, link.tick, "link.tick", dt)
    away.tick()
    local player = game.player()

    send_in = send_in - dt
    -- (a copy sends each pose the main link read; none for a while: it reads its own)
    local fresh_pose = tags and my_pose.n ~= my_pose_sent
    if fresh_pose or send_in <= (tags and -0.1 or 0) then
        send_in = 1.0 / cfg.phase1.send_hz
        if not fresh_pose then perf.run("pose", sample, player) end
        my_pose_sent, my_combat = my_pose.n, my_pose.combat
        step("send")
        if my_pose.head then
            local ps = perf.start()
            seq = seq + 1
            -- The car we're driving travels with the pose: same rate, same redundancy. Or the car we stand on.
            -- Segments after the pose, each its own "|".
            local car = vehicles.drive_line() or vehicles.base_line(player)
            local line = my_pose.head .. string.format(" %.3f ", now) .. my_pose.lean
            if car then line = line .. "|" .. car end
            link.send(seq, pose_out:pack(seq, line))
            perf.stop("pose.send", ps)
        end
    end

    step("poll")
    local ps = perf.start()
    local pseq, payload = link.poll()
    pseq = tonumber(pseq)
    if pseq and payload then
        -- A big step back means the other game restarted its count; a small one is a late packet.
        if pose_gaps.seq and pseq < pose_gaps.seq - 30 then pose_gaps.seq = nil end
        for _, e in ipairs(posepack.unpack(pseq, payload, pose_gaps.seq)) do
            if pose_gaps.seq then pose_gaps.skipped = pose_gaps.skipped + (e.seq - pose_gaps.seq - 1) end
            pose_gaps.seq = e.seq
            if e.live then pose_gaps.got = pose_gaps.got + 1 else pose_gaps.recovered = (pose_gaps.recovered or 0) + 1 end
            local body, rest = e.line:match("^([^|]*)|?(.*)$")
            -- (an FPV quad segment from an older SurrounSync is read and left alone)
            local base, _, car = poseline.segments(rest)
            if car then vehicles.drive_sample(car) end
            local pose = poseline.parse(body)
            if pose then
                pose.base = base
                local t = pose_clock:place(pose.sent, now, not e.live)
                if t or not pose.sent then remote:push(t or now, pose) end
                last_rx = now; first_rx = first_rx or now; rx_count = rx_count + 1
            end
        end
    end
    perf.stop("pose.poll", ps)
    step("state")
    if not connected and now - last_rx < 1 then
        connected = true
        guest_closed = false
        local who = link.peer_name()
        if mate then
            log.info("phase1: " .. who .. " (another guest) connected")
        elseif role == "guest" then
            -- (the name tag shows the link's state, netq.tag - no card: user 2026-10-31)
            if session.state() == "joined" then log.info("phase1: reconnected to " .. who) end
        else
            log.info("phase1: " .. who .. " connected")
        end
    -- (kit 2026-10-31: the host 30 s in its pause menu read "Lost connection" on the guest beside "in the game menu")
    elseif connected and now - last_rx > 30 and not (busy_where(peer_where) or busy_where(session.where()) or away.in_menu()) then
        connected = false
        if mate then log.info("phase1: lost " .. link.peer_name() .. " (another guest)")
        elseif role == "host" and (peer_where == "own" or guest_closed) then
            -- (a guest that went home ends its link a moment later: "X left your world" already said it; one whose
            -- game closed: "X's game closed" did)
            log.info("phase1: " .. link.peer_name() .. (guest_closed and "'s game closed and the link ended" or " went home and disconnected"))
        -- (the name tag says it, no card: user 2026-10-31; tools/sessionwatch.py reads this wording)
        else log.warn("phase1: Lost connection to " .. link.peer_name() .. ".") end
    end

    -- (a mate is another guest: only the host's goodbye ends the session)
    if role == "guest" and not mate then
        local bye = link.get_blob("bye")
        if bye and bye ~= bye_seen then
            bye_seen = bye
            local said = tonumber(bye:match("^stop (%d+)") or "")
            if session.state() == "joined" and session.realm_joined() then
                local first, next_host = require("mirror.peers").first_guest()
                if first then
                    -- (the Realm session's live card: realmplay says "You're hosting ..." in it once the takeover is done)
                    notify.show(link.peer_name() .. " left the Realm. You stay right here and host it now - one moment...", "info", "realm")
                else
                    notify.show(link.peer_name() .. " left the Realm. " .. tostring(next_host) .. " hosts it next - taking you there...", "info", "realm")
                end
                session.realm_host_left(not first)
            elseif session.state() == "joined" then
                notify.show(link.peer_name() .. " ended the session. Taking you home with your character...", "info", "trip")
                session.go_home_now()
            elseif said and opened_at and said < opened_at then
                -- the host's goodbye from before this link (it stopped earlier, then hosted again): old news.
                -- (in-game: "Test-host stopped hosting." while joining their Realm. Only this message is skipped;
                -- a joined guest always goes home, whatever the two PCs' clocks say)
                log.info("phase1: an old goodbye from " .. link.peer_name() .. " - ignored")
            else
                notify.show(link.peer_name() .. " stopped hosting." .. (session.host_stopped() and " You stay in your world." or ""), "info")
            end
        end
    end

    step("where")
    local mine_where = session.where()
    if mine_where ~= my_where then
        my_where = mine_where
        link.put_blob("where", mine_where)
        log.info("phase1: told the other game I'm " .. mine_where)
    end
    local w = link.get_blob("where")
    if w and w ~= peer_where then
        local was = peer_where
        peer_where = w
        log.info("phase1: the other game is " .. w)
        -- (not on the arriving <-> loading flicker while the guest's game saves after its load: that dropped
        -- the item pairings made a moment ago)
        if role == "host" and w == "loading" and was ~= "arriving" then loot.guest_arriving() end
        if mate and w == "joined" and session.in_world() then notify.show(link.peer_name() .. " is here too.", "good") end
        if role == "host" then
            local who = link.peer_name()
            -- (a join goes loading -> arriving -> joined: only "loading" here never announced the guest)
            if w == "joined" and (was == "loading" or was == "arriving") and not guest_announced then
                guest_announced = true
                notify.show(who .. " joined " .. (require("mirror.realmplay").hosting() or "your world") .. ".", "good")
                util.safe(pings.resend_mine, "pings.resend_mine")
            elseif (guest_announced and (w == "leaving" or w == "own")) or (w == "own" and was == "loading") then
                guest_announced = false
                notify.show(who .. " left " .. (require("mirror.realmplay").hosting() or "your world") .. ".", "info")
                session.checkpoint("guest left")
            end
        end
    end

    local ps = away.wrap(link.peer_state(now - last_rx))
    if role == "host" and (peer_where == "joined" or busy_where(peer_where)) and ps == "gone" then
        guest_gone_t = (guest_gone_t or 0) + dt
        local wait = link.peer_game_gone() and 2 or (cfg.save and cfg.save.guest_gone_reset or 30)
        if guest_gone_t >= wait then
            guest_gone_t = nil
            log.info("phase1: the guest's game is gone - forgetting it was in my world")
            peer_where, guest_announced, guest_closed = nil, false, true
            if ghost.exists() then ghost.destroy("guest gone") end
            session.save_now()
            notify.show(link.peer_name() .. "'s game closed. Their character is safe on their side.", "info")
        end
    elseif ps == "ok" or ps == "menu" then
        guest_gone_t = nil
    end

    if not quiet_logged and last_rx > 0 and now - last_rx > 10 then
        quiet_logged = true
        log.warn("phase1: no data from the other game for 10 s (paused, loading or closed)")
    elseif quiet_logged and now - last_rx < 1 then
        quiet_logged = false
        log.info("phase1: the other game is back")
    end
    step("life")
    local okd, dead = pcall(read_dead, player)
    dead = okd and dead
    if dead ~= my_dead then
        my_dead = dead
        if dead then
            -- (its own blob: a "life" other than "dead" reads as alive in an older game)
            deaths = deaths + 1
            local h = fire.last_hit()
            local cause = h and string.format("%s, %.0f damage %.1f s before", h.cls, h.amt, os.clock() - h.at) or "no damage seen"
            link.put_blob("death", deaths .. "|" .. cause)
            log.info("phase1: I died - last hit: " .. cause)
        end
        link.put_blob("life", dead and "dead" or "alive")
        log.info("phase1: told the other game I'm " .. (dead and "dead" or "alive"))
    end
    local death = link.get_blob("death")
    if death then peer_death, death_told = death, false end
    local life = link.get_blob("life")
    if life then
        local d = life == "dead"
        if d ~= peer_dead then
            peer_dead = d
            revived_at = not d and now or nil
            log.info("phase1: the other player is " .. (d and "dead - hiding their ghost" or "alive again"))
        end
    end
    -- (a death from before this link, handed out at connect, is only kept: logged with the next death)
    if peer_dead and peer_death and not death_told then
        death_told = true
        log.info("phase1: " .. link.peer_name() .. " died - their last hit: " .. (peer_death:match("^%d+|(.*)$") or peer_death))
    end

    local fresh = now - last_rx < cfg.phase1.peer_timeout
    -- The players can see each other a little before the arrival is confirmed (see session.where).
    local together = same_world() or (role == "guest" and not mate and session.where() == "arriving")
        or (role == "host" and peer_where == "arriving")
    time_check_in = time_check_in - dt
    if my_dead and together and time_check_in <= 0 then
        time_check_in = 0.5
        local gs, td = util.cdo("/Script/Engine.Default__GameplayStatics"), nil
        pcall(function() td = gs:GetGlobalTimeDilation(player) end)
        if type(td) == "number" and td < 0.99 then
            pcall(function() gs:SetGlobalTimeDilation(player, 1.0) end)
            log.info(string.format("phase1: dead in co-op - game time back from %.2fx to real time (the other player plays on)", td))
        end
    end
    step("ghost check")
    ghost.check(dt)   -- (one the game removed itself is let go here and spawned again below)
    if peer_dead and ghost.exists() then
        ghost.destroy("peer dead")
    elseif not together and ghost.exists() then
        ghost.destroy("not in the same world")
    elseif not fresh and ghost.exists() then
        ghost.destroy("peer silent " .. cfg.phase1.peer_timeout .. " s")
    elseif together and fresh and not peer_dead and not ghost.exists() and not save_guard.busy() and game.world()
            and (not revived_at or now - revived_at > 0.75) then
        local n = remote:newest()
        perf.run("ghost.spawn", ghost.spawn, game.world(), n.loc, n.yaw, ghost_kind)
    end

    local pose_delay = pose_clock:delay(dt)
    if ghost.exists() then
        if now - last_rx > cfg.phase1.hold_after then
            perf.run("ghost", ghost.apply, on_car(remote:newest()), false)
        else
            perf.run("ghost", ghost.apply, on_car(remote:at(now - pose_delay, util, cfg.phase1.max_extrapolation)), true)
        end
    end

    step("look")
    local switching = anim.count() ~= look_anims or my_combat ~= look_combat
    if switching then
        look_anims, look_combat, look_fast_until = anim.count(), my_combat, now + 1.5
        look_in = math.min(look_in, 0.05)
    end
    look_in = look_in - dt
    if look_in <= 0 then
        look_in = now < look_fast_until and 0.15 or cfg.phase1.look_interval
        local ads = false
        pcall(function() ads = player["IsADS?"] == true end)
        local mine = not ads and look.capture(player) or my_look
        if mine and mine ~= my_look then
            my_look = mine
            link.put_blob("look", mine)
            log.info("phase1: sent look (" .. select(2, mine:gsub("\n", "")) + 1 .. " lines; gear: " .. look.gear_summary(mine) .. ")")
        end
        local hello = (now - last_rx < 5) and link.get_blob("hello") or nil
        if hello then
            local v = tonumber(hello:match("protocol (%d+)") or "")
            if v ~= peer_protocol then
                peer_protocol = v
                if v == PROTOCOL then
                    log.info("phase1: the other game runs the same SurrounSync protocol (" .. PROTOCOL .. ")")
                else
                    local key = not v and "version_differs" or v < PROTOCOL and "peer_older" or "me_older"
                    notify.show(require("mirror.i18n").t(key, link.peer_name()), "bad", "version")
                    log.error(string.format("phase1: PROTOCOL MISMATCH - this game %d, the other %s. Restart the game that wasn't "
                        .. "restarted after the last update; until then sync is unreliable.", PROTOCOL, tostring(v)))
                end
            end
            local b = hello:match("build (%d+)")
            if b ~= peer_build then
                peer_build = b
                if b and my_build and b ~= my_build then
                    notify.show(require("mirror.i18n").t("game_build", link.peer_name()), "bad", "game_build")
                    log.error("phase1: GAME BUILD MISMATCH - this game " .. my_build .. ", the other " .. b
                        .. ". The joined world can break; both players need the same game update.")
                elseif b and my_build then
                    log.info("phase1: both games run SurrounDead build " .. b)
                end
            end
        end
        -- a join keeps the host busy: its announcement came 11 s after its first poses once (false alarm, 2026-10-25)
        if peer_protocol == nil and not hello_missing_logged and first_rx and now - first_rx > 30 then
            hello_missing_logged = true
            log.error("phase1: the other game sends poses but no protocol announcement - it runs an OLDER SurrounSync; restart it")
            notify.show(require("mirror.i18n").t("peer_older", link.peer_name()), "bad", "version")
        end
    end
    local theirs = link.get_blob("look")
    if theirs then peer_look = theirs; look_dirty = true end
    local g = ghost.get()
    if look_retry and g then
        look_retry.t = look_retry.t - dt
        if look_retry.t <= 0 then
            look_retry.n = look_retry.n + 1
            if look_retry.n > 40 then look_retry = nil else look_retry.t, look_dirty = 3.0, true end
        end
    end
    -- (the look swaps the ghost's skeletal meshes, which waits for its animation task: only with animation on the game
    -- thread, animgate.lua - else this check comes again next frame)
    -- (a few ms of it a frame: look.apply goes on where it stopped until the whole look is on)
    if g and peer_look and (look_dirty or look.applying() or applied_to ~= ghost.generation())
            and require("mirror.animgate").safe_now() then
        if applied_to ~= ghost.generation() then look.forget() end
        applied_to, look_dirty = ghost.generation(), false
        local miss = 0
        perf.run("look", util.safe, function() miss = look.apply(g, peer_look, LOOK_BUDGET) end, "phase1.look")
        if miss ~= nil then
            if miss == 0 then look_retry = nil elseif not look_retry then look_retry = { t = 3.0, n = 0 } end
            if cfg.diagnostics then dump_look_in = 2.0 end
        end
    end
    if dump_look_in and g then
        dump_look_in = dump_look_in - dt
        if dump_look_in <= 0 then
            dump_look_in = nil
            util.safe(look.dump, "phase1.look_dump", g)
        end
    end

    -- every system runs under util.safe: one that raises must not skip the systems after it (and frame_end) each frame
    -- (glue "systems": what the ~40 runs below cost besides themselves - live 2026-10-31 "glue look" was 0.4 ms/frame)
    if not tags then perf.glue("systems") end
    perf.run("save_guard", util.safe, save_guard.tick, "save_guard.tick", dt, game.world())
    if mate then
        -- another guest: only what shows them (the world comes from the host link)
        perf.run("anim", util.safe, anim.tick, "anim.tick")
        perf.run("fire", util.safe, fire.tick, "fire.tick", dt)
        perf.run("netq", util.safe, netq.tick, "netq.tick", dt, first_rx and (now - last_rx) or math.huge)
        perf.run("chat", util.safe, chat.tick, "chat.tick")
        perf.run("teleport", util.safe, teleport.tick, "teleport.tick", dt)
        perf.run("compat", util.safe, compat.tick, "compat.tick")
        perf.run("voice", util.safe, voice.tick, "voice.tick", dt)
        perf.run("pvp", util.safe, pvp.tick, "pvp.tick", dt)
        perf.run("downed", util.safe, downed.tick, "downed.tick", dt)
        perf.run("treat", util.safe, treat.tick, "treat.tick", dt)
        perf.run("glider", util.safe, glider.tick, "glider.tick", dt)
        perf.run("nametag", util.safe, nametag.tick, "nametag.tick", dt)
        perf.run("lights", util.safe, lights.tick, "lights.tick", dt, remote:newest())
        perf.run("tactical", util.safe, tactical.tick, "tactical.tick", dt)
        perf.run("throwables", util.safe, throwables.tick, "throwables.tick", dt)
        perf.run("nuke", util.safe, nuke.tick, "nuke.tick", dt)
        perf.run("vehicles", util.safe, vehicles.tick, "vehicles.tick", dt)
        perf.run("group", util.safe, group.tick, "group.tick", dt)
        perf.run("zombies", util.safe, zombies.tick, "zombies.tick", dt)
        perf.run("corpses", util.safe, corpses.tick, "corpses.tick", dt)
        status_in = status_in - dt
        if status_in <= 0 then status_in = cfg.phase1.status_interval; status() end
        return
    end
    local iw = session.in_world()
    local turn, tdt = other_frame(dt, iw ~= naps_world)
    if iw ~= naps_world then naps_world = iw; wake_naps() end
    napped("keepalive", "keepalive.tick", keepalive.tick, dt)
    perf.run("session", util.safe, session.tick, "session.tick", dt)
    perf.run("anim", util.safe, anim.tick, "anim.tick")
    perf.run("zombies", util.safe, zombies.tick, "zombies.tick", dt)
    perf.run("fire", util.safe, fire.tick, "fire.tick", dt)
    perf.run("drops", util.safe, drops.tick, "drops.tick", dt)
    if turn then perf.run("world", util.safe, world.tick, "world.tick", tdt) end
    napped("camps", "camps.tick", require("mirror.camps").tick, dt)
    napped("airdrops", "airdrops.tick", require("mirror.airdrops").tick, dt)
    napped("prefabs", "prefabs.tick", require("mirror.prefabs").tick, dt)
    napped("rolled", "rolled.tick", require("mirror.rolled").tick, dt)
    if turn then
        perf.run("places", util.safe, require("mirror.places").tick, "places.tick", tdt)
        perf.run("doors", util.safe, doors.tick, "doors.tick", tdt)
        perf.run("infest", util.safe, infest.tick, "infest.tick", tdt)
        perf.run("horde", util.safe, horde.tick, "horde.tick", tdt)
        perf.run("split", util.safe, split.tick, "split.tick", tdt)
        if not tags then perf.run("jobs", util.safe, util.jobs_tick, "util.jobs_tick", 0.004) end   -- (one list per game)
        perf.run("power", util.safe, power.tick, "power.tick", tdt)
        perf.run("towing", util.safe, require("mirror.towing").tick, "towing.tick", tdt)
        perf.run("startgps", util.safe, require("mirror.startgps").tick, "startgps.tick", tdt)
    end
    perf.run("audio", util.safe, audio.tick, "audio.tick", dt)
    perf.run("loot", util.safe, loot.tick, "loot.tick", dt)
    perf.run("looted", util.safe, looted.tick, "looted.tick", dt)
    if turn then
        perf.run("builds", util.safe, builds.tick, "builds.tick", tdt)
        perf.run("pings", util.safe, pings.tick, "pings.tick", tdt)
    end
    perf.run("netq", util.safe, netq.tick, "netq.tick", dt, first_rx and (now - last_rx) or math.huge)
    if turn then
        perf.run("chat", util.safe, chat.tick, "chat.tick")
        perf.run("compat", util.safe, compat.tick, "compat.tick")
    end
    perf.run("teleport", util.safe, teleport.tick, "teleport.tick", dt)
    napped("voice", "voice.tick", voice.tick, dt)
    perf.run("pvp", util.safe, pvp.tick, "pvp.tick", dt)
    perf.run("downed", util.safe, downed.tick, "downed.tick", dt)
    perf.run("treat", util.safe, treat.tick, "treat.tick", dt)
    perf.run("glider", util.safe, glider.tick, "glider.tick", dt)
    perf.run("corpses", util.safe, corpses.tick, "corpses.tick", dt)
    perf.run("deathbags", util.safe, deathbags.tick, "deathbags.tick", dt)
    perf.run("nametag", util.safe, nametag.tick, "nametag.tick", dt)
    perf.run("lights", util.safe, lights.tick, "lights.tick", dt, remote:newest())
    perf.run("tactical", util.safe, tactical.tick, "tactical.tick", dt)
    perf.run("throwables", util.safe, throwables.tick, "throwables.tick", dt)
    perf.run("vehicles", util.safe, vehicles.tick, "vehicles.tick", dt)
    if turn then
        perf.run("nuke", util.safe, nuke.tick, "nuke.tick", tdt)
        perf.run("debugmenu", util.safe, debugmenu.tick, "debugmenu.tick", tdt)
        perf.run("harvest", util.safe, harvest.tick, "harvest.tick", tdt)
    end
    -- (the main link only, the messages are the game's: run by every copy, their clock went as many times too fast as
    -- there were guests, and a message was gone in a second)
    if not tags then perf.run("notify", util.safe, notify.tick, "notify.tick", dt) end
    -- dev command files run arbitrary Lua (eval): only on test installs (devtest = on)
    if cfg.devtest then perf.run("devtest", util.safe, devtest.tick, "devtest.tick", dt) end

    status_in = status_in - dt
    if status_in <= 0 then status_in = cfg.phase1.status_interval; perf.run("status", util.safe, status, "phase1.status") end
end

function phase1.connected() return now - last_rx < 15 end

function phase1.can_switch()
    if not started then return true end
    if role == "guest" then return session.state() == "idle" end
    return not (peer_where == "joined" or busy_where(peer_where))
end

local function reset_link_state()
    wake_naps()
    if ghost.exists() then ghost.destroy("co-op restarted in another role") end
    peer_protocol, peer_build, quiet_logged, hello_missing_logged = nil, nil, false, false
    my_dead, peer_dead, connected, revived_at = nil, false, false, nil
    last_rx, first_rx, rx_count = -math.huge, nil, 0
    my_look, peer_look, applied_to, look_dirty = nil, nil, nil, false
    my_where, peer_where, guest_announced = nil, nil, false
    -- the link remembers blobs it handed out: the other game's unchanged hello/look after a stop + host again
    -- never came back -> "it runs an OLDER SurrounSync" 30 s later (in-game, a Realm opened after stop hosting)
    link.reset_blob("hello")
    link.reset_blob("look")
    link.reset_blob("mods") -- compat.reset forgets the friend's list too
    link.reset_blob("light")
    -- and the ones whose state was just cleared: a copy stopped for 20 s of silence (peers.lua) starts again with
    -- peer_where nil, and an unchanged "joined" was never handed out again -> no ghost, the world-gated systems off
    link.reset_blob("where")
    link.reset_blob("life")
    link.reset_blob("death")
    link.reset_blob("diff")
    away.reset()
    netq.reset()
    compat.reset()
    pose_gaps.seq = nil
end

function phase1.peer_where() return peer_where end

-- (the pause/settings menu stops game ticks; UE4SS's game-thread loops still run: away.lua)
function phase1.menu_watch()
    if not started then return end
    local can = util.valid(game.player()) and not busy_where(session.where())
    away.idle(can)
    -- (the host-gone countdown goes on in the pause menu: session.menu_tick)
    if can and role == "guest" and not mate and not tags and away.stalled() then
        util.safe(session.menu_tick, "session.menu_tick")
    end
end
-- What the host goes on doing for its guests while it sits in the menu (away.serve), per guest: the link, then what
-- players trade over it. Saves wait for the first tick after the menu (session.checkpoint only notes that one is due).
local MENU_SYSTEMS = {
    { "link.tick", function(dt) link.tick(dt) end },
    { "loot.tick", function(dt) loot.tick(dt) end },
    { "looted.tick", function(dt) looted.tick(dt) end },
    { "corpses.tick", function(dt) corpses.tick(dt) end },
}
function phase1.serve_menu()
    if not started or role ~= "host" or mate or peer_where ~= "joined" then return false end
    -- (a save loaded from this menu: only the main copy's session hears of it, and a host's session.where() never says)
    local can = util.valid(game.player()) and not peers.main("mirror.session").loading()
    return away.serve(can, MENU_SYSTEMS)
end
local menu_watching, menu_serving = false, false
-- (runs only while the host is in its menu: the watch below starts it, it ends itself with the next game tick)
local function serve_loop()
    local any = false
    peers.each("mirror.phase1", function(m) any = m.serve_menu() or any end)
    if any then return end
    menu_serving = false
    return true
end
local function watch_menu()
    if menu_watching then return end
    menu_watching = util.game_loop(1000, function()
        local any = false
        peers.each("mirror.phase1", function(m) m.menu_watch(); any = m.serve_menu() or any end)
        if any and not menu_serving then
            menu_serving = util.game_loop(100, serve_loop, "phase1.serve_menu") ~= nil
        end
    end, "phase1.menu_watch") ~= nil
end

-- group split (group.lua): the other guest's ghost here becomes a body the AI goes for ("host") or goes back
-- to a cosmetic one ("guest"); it respawns as that kind with the next pose
function phase1.set_ghost_kind(k)
    if k == ghost_kind then return end
    ghost_kind = k
    if ghost.exists() then ghost.destroy("group split: " .. (k == "host" and "the AI here goes for this player" or "back to normal")) end
end

function phase1.say_bye()
    link.put_blob("bye", "stop " .. os.time())
    -- the host: every guest gets it (their copies' links)
    if not tags then peers.each("mirror.phase1", function(m) if m ~= phase1 then m.say_bye() end end) end
end

function phase1.stop()
    if not started then return end
    log.info("phase1: co-op stopped (" .. tostring(role) .. ")")
    util.safe(downed.stop, "downed.stop")
    util.safe(treat.stop, "treat.stop")
    util.safe(glider.stop, "glider.stop")
    util.safe(corpses.stop, "corpses.stop")
    if not mate then util.safe(loot.stop, "loot.stop") end   -- (a mate copy's loot is the game's own one)
    reset_link_state()
    if not tags then peers.stop(); link.bridge_cmd("stop") end
    started, cur_peer = false, nil
end

function phase1.init(c, r, peer_id, t)
    if started and r == role and (peer_id or "") == (cur_peer or "") then return end
    if started then
        log.info(string.format("phase1: switching from %s to %s%s", tostring(role), r, peer_id and (" (" .. tostring(peer_id) .. ")") or ""))
        reset_link_state()
    end
    started = true
    cur_peer = peer_id
    mate, tags = r == "mate", t
    -- a mate is another guest in the host's world: to the modules it's a guest link like the host's
    cfg, role = c, (r == "mate") and "guest" or r
    if not tags then peers.start(cfg, role) end
    ghost_kind = (role == "host") and "host" or "guest"
    remote = track.new(3.0)
    teleport.set_locator(function()
        local n = remote:newest()
        return n and n.loc and { X = n.loc.X, Y = n.loc.Y, Z = n.loc.Z } or nil
    end)
    keepalive.configure(cfg)
    perf.configure(cfg)
    save_guard.configure(cfg, function() end)
    -- a copy for another player (peers.lua) has its own ghost module: main.lua only set up the first one
    if tags then ghost.configure(cfg) end
    link.configure(cfg)
    local mine, theirs = link.open(role, peer_id, tags)
    opened_at = os.time()
    link.put_blob("hello", "SurrounSync protocol " .. PROTOCOL .. " role " .. role .. (my_build and (" build " .. my_build) or ""), true)
    notify.configure(cfg)
    -- (every copy: a mate's name tag says it too)
    netq.set_why(function()
        if busy_where(peer_where) then return "loading" end
        return away.wrap(link.peer_state(now - last_rx))
    end)
    if mate then
        anim.init(cfg)
        fire.init(cfg, role)
        game.on_world_reset(function() ghost.forget(); look.forget() end)
        tactical.init(cfg)
        throwables.init(cfg, same_world)
        nuke.init()
        vehicles.init(cfg, role, session, true)
        group.init(cfg, session)
        nametag.init(cfg)
        voice.init(same_world)
        pvp.init(role, same_world)
        downed.init(cfg, same_world, false)
        treat.init(cfg, same_world)
        glider.link_init(same_world)
        game.on_ready(function() save_guard.install() end)
        game.on_tick(on_tick)
        log.info(string.format("phase1: another guest (%s), sending %s, reading %s", tostring(peer_id), mine, theirs))
        return
    end
    session.init(cfg, role, phase1.connected)
    if not tags then watch_menu() end
    session.set_peer_state(function() return away.wrap(link.peer_state(now - last_rx)) end)
    session.set_guest_in(function() return peer_where == "joined" or busy_where(peer_where) end)
    session.set_peer_locator(function()
        local n = remote:newest()
        return n and n.loc and { X = n.loc.X, Y = n.loc.Y, Z = n.loc.Z } or nil
    end)
    invdiag.init(cfg)
    anim.init(cfg)
    zombies.init(cfg, role, session)
    fire.init(cfg, role)
    drops.init(cfg, role, session)
    world.init(cfg, role, session, phase1.connected)
    require("mirror.camps").init(cfg, role, session, phase1.connected)
    require("mirror.airdrops").init(cfg, role, session, phase1.connected)
    require("mirror.prefabs").init(cfg, role, session, phase1.connected)
    require("mirror.rolled").init(cfg, role, session, phase1.connected)
    require("mirror.places").init(cfg, role, session, phase1.connected)
    doors.init(cfg, role, session, phase1.connected)
    infest.init(cfg, role, session, same_world)
    horde.init(cfg, role, session, same_world)
    split.init(cfg, role, session, phase1.revived_age, teleport.busy)
    power.init(cfg, role, session)
    require("mirror.towing").init(cfg, role, session)
    require("mirror.startgps").init(session)
    audio.init(cfg, role, session, zombies, fire)
    loot.init(cfg, role, session)
    looted.init(cfg, role, session)
    downed.init(cfg, same_world, not tags)
    treat.init(cfg, same_world)
    glider.link_init(same_world)
    builds.init(cfg, role, session)
    pings.init(cfg, role, session)
    corpses.init(cfg, role, zombies, session)
    game.on_world_reset(function() ghost.forget(); look.forget(); keepalive.forget(); world.forget() end)
    tactical.init(cfg)
    throwables.init(cfg, same_world)
    nuke.init()
    debugmenu.init()
    vehicles.init(cfg, role, session)
    harvest.init(cfg, role, same_world)
    deathbags.init(cfg, role, session, same_world)
    zombies.set_guest_center(function()
        local gl = ghost.location()
        if gl or role ~= "host" or not same_world() then return gl end
        local n = remote:newest()
        return n and n.loc and { X = n.loc.X, Y = n.loc.Y, Z = n.loc.Z } or nil
    end)
    nametag.init(cfg)
    voice.init(same_world)
    pvp.init(role, same_world)
    devtest.init(role, zombies, loot)
    game.on_ready(function()
        save_guard.install()
        if role == "guest" and not connected and not (peer_id and peer_id ~= "") then
            log.info("phase1: looking for the host")
        end
    end)
    game.on_tick(on_tick)
    log.info(string.format("phase1: role=%s, sending %s, reading %s", role, mine, theirs))
end

-- The body limit ticks on its own, also outside co-op (when this file loads, which the menu does early).
util.safe(function() require("mirror.bodycap").init(phase1.started) end, "bodycap.init")

return phase1
