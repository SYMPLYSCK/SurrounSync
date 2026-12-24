-- First aid for a teammate (user 2026-12-23: "players can use medical items on other players too heal them").
-- Look at a teammate within REACH_CM ("[H] Treat <name>" under the crosshair) and hold H: the treat menu
-- (treatmenu.lua, user 2026-12-23: "a nice radial menu ... choose which medical items to use") rings the medical items
-- in my inventory that would help them, the best first (meds.lua); let go of H on one to use it, in the middle to
-- cancel. A tap of H uses the best one at once. The item is used on them over its own use time, with its use animation
-- on me (the other screens see it through anim.lua) and a bar on both screens. H again, walking off or looking away
-- stops it; nothing is used up. Done, the item is used up in my inventory first (mine: one owner), then "T" tells them and their
-- own game applies the item to their own character, once per T (the game's own medical code: meds.apply). Their
-- answer "R" says what it did; one they couldn't take (dead, the item unknown there, too soon) gives the item back.
-- A lost answer gives nothing back: an item is never made twice. Down (downed.lua), the item gets them up first.
-- Each player says their own health and what ails them ("S", 2/s at most while it changes): what is worth using on
-- them, the health bar under their name tag, and a player whose version says nothing never gets a prompt.
-- One copy of this file per other player (peers.lua, mates too); the copies agree on one target, nearest the
-- crosshair, so one press treats one player.

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local events = require("mirror.events")
local ghost = require("mirror.ghost")
local link = require("mirror.link")
local notify = require("mirror.notify")
local peers = require("mirror.peers")
local meds = require("mirror.meds")
local downed = require("mirror.downed")
local tm = require("mirror.treatmenu")

local treat = {}

local REACH_CM, KEEP_CM = 250, 350      -- start within REACH_CM; while treating or the menu is up, KEEP_CM
local AIM_DEG, KEEP_DEG = 35, 70        -- how far off the crosshair (left/right) they may be
local HOLD_S = 0.25                     -- H held this long opens the menu; a shorter press uses the best item
local KEYS = { "H", "Gamepad_DPad_Right" }
local SAY_GAP_S, SAY_AGAIN_S = 0.5, 5.0 -- my status: at most this often while it changes, and again this often
local HEARD_S = 15.0                    -- their status older than this: not known (they left, an older version)
local CAND_S = 0.25                     -- a copy's claim on the target lasts this long without a tick
local ANSWER_S = 30.0                   -- an answer not in by then isn't coming (nothing is given back)
local MIN_GAP_S = 1.0                   -- their treatments of me at most this often (a real one takes longer)
local UP_WAIT_S = 3.0                   -- down when treated: the item works once I'm up, this long at most
local BUSY_MAX_S = 10.0                 -- a treatment is never longer (meds.lua MAX_S 6 s)

-- cand: copy key -> { s = score, t } (the target); busy: the copy treating its player or with the menu up (H is its
-- own till it ends); up: items waiting for me to get up { da, by, t, s, id, back, scale }
local sh = peers.shared("treat", { cand = {}, up = {} })
local stats = peers.shared("treat.stats", { gave = 0, got = 0, stopped = 0, refused = 0, back = 0 })
local key = {}
local on = false
local same_world = function() return false end
local sure, live = nil, nil
local sess = tostring(os.time())
local next_id = 0
local peer = {}          -- this copy's player: st (their status), heard (when), job (their treatment of me)
local job = nil          -- my treatment of this copy's player: { id, da, name, t0, secs, up = H let go since }
local waiting = {}       -- id -> { da, name, t }: used up and sent, their answer not in yet
local applied = {}       -- "<sess> <id>" -> true: their T's applied here (each once)
local last_in = -math.huge
local said, said_at = nil, -math.huge
local press, armed = 0.0, false
local ring = nil         -- the menu up for this copy's player: { items (as treatmenu has them), sig }
local PROMPT_S = 0.1

local function name() return link.peer_name() or "Your teammate" end
-- this copy's own cards (another copy clearing its prompt never takes mine)
local function card(k) return k .. "." .. name() end

local function key_held()
    -- (Ctrl+H is the host menu, menu.lua)
    if game.key_down("LeftControl") or game.key_down("RightControl") then return false end
    for _, k in ipairs(KEYS) do if game.key_down(k) then return true end end
    return false
end

-- why I can't treat anyone now (nil: I can)
local function me_busy()
    local p = game.player()
    if not util.valid(p) then return "no player" end
    local dead = false
    pcall(function() dead = p["PlayerDead?"] == true end)
    if dead then return "dead" end
    if downed._shared.down then return "down" end
    local cursor = false
    pcall(function() cursor = game.controller().bShowMouseCursor == true end)
    if cursor then return "menu" end
    local v = peers.main("mirror.vehicles")
    if v.my_car() or v.my_ride() then return "car" end
    return nil
end

-- their ghost: distance (cm) and how far off my view (degrees, left/right)
local function aim()
    local p, g = game.player(), ghost.location()
    if not (g and util.valid(p)) then return nil end
    local l, yaw
    pcall(function() l = util.vec(p:K2_GetActorLocation()) end)
    pcall(function() yaw = game.controller():GetControlRotation().Yaw end)
    if not (l and yaw) then return nil end
    local d, dx, dy = util.dist(l, g), g.X - l.X, g.Y - l.Y
    if dx * dx + dy * dy < 1 then return d, 0 end
    return d, math.abs((math.deg(math.atan(dy, dx)) - yaw + 540) % 360 - 180)
end

local function heard() return peer.st ~= nil and os.clock() - peer.heard <= HEARD_S end

-- the copy whose player is nearest my crosshair (fresh claims only)
local function chosen()
    local t, best, bs = os.clock(), nil, math.huge
    for k, c in pairs(sh.cand) do
        if t - c.t > CAND_S then sh.cand[k] = nil
        elseif c.s < bs then best, bs = k, c.s end
    end
    return best == key
end

-- the menu down (gone: with the world); the item pointed at when it went, or nil
local function close_menu(gone)
    if not ring then return nil end
    local items = ring.items
    ring = nil
    if sh.busy == key then sh.busy = nil end
    local i = tm.close(key, gone)
    return i and items[i]
end

-- gone: the world went (its objects are freed memory: the animation isn't touched, meds.reset drops it)
local function stop_job(why, quiet, gone)
    if not job then return end
    if sh.busy == key then sh.busy = nil end
    tm.hint(key, nil)
    live:send("C " .. job.id)
    if not gone then meds.stop_use() end
    if not quiet then
        stats.stopped = stats.stopped + 1
        notify.show("Stopped treating " .. job.name .. " (" .. why .. ") - nothing used.", "info", card("treat.do"), true)
        log.info("treat: stopped treating " .. job.name .. ": " .. why)
    else
        notify.clear(card("treat.do"))
    end
    job, armed, press = nil, false, 0.0
end

local function start_job(o)
    next_id = next_id + 1
    local secs = meds.use_secs(o.da)
    job = { id = next_id, da = o.da, name = name(), t0 = os.clock(), secs = secs, up = false }
    sh.busy, sh.busy_t, sh.cand[key] = key, os.clock(), nil
    live:send(string.format("P %d %s %.1f", job.id, o.da, secs))
    meds.play_use(o.da)
    log.info(string.format("treat: treating %s with %s (%.1f s)", job.name, meds.short(o.da), secs))
end

local function finish_job()
    local j = job
    job, armed, press = nil, false, 0.0
    if sh.busy == key then sh.busy = nil end
    tm.hint(key, nil)
    meds.stop_use(true)
    local ok, err = meds.consume(j.da)
    if not ok then
        live:send("C " .. j.id)
        notify.show("Couldn't use the " .. meds.short(j.da) .. " (" .. tostring(err) .. ").", "warn", card("treat.do"), true)
        log.warn("treat: using " .. j.da .. " up failed: " .. tostring(err))
        return
    end
    -- (my First Aid skill goes with it: their game heals by it, not by theirs; I get the first aid XP)
    sure:send(string.format("T %s %d %s %.3f", sess, j.id, j.da, meds.first_aid()))
    waiting[j.id] = { da = j.da, name = j.name, t = os.clock() }
    meds.reward(j.da)
    stats.gave = stats.gave + 1
    notify.show("Used " .. meds.short(j.da) .. " on " .. j.name .. ".", "good", card("treat.do"), true)
    log.info("treat: used " .. j.da .. " on " .. j.name .. " (" .. j.id .. ")")
end

local function job_tick(dt)
    local why = me_busy()
    -- (H pressed again once it was let go: the tap or the menu that started it ended with H up)
    local held = key_held()
    if not held then job.up = true elseif job.up and not why then why = "cancelled" end
    if not why then
        local d, off = aim()
        if not d or d > KEEP_CM then why = "too far"
        elseif off > KEEP_DEG then why = "looked away" end
    end
    if not why and not heard() then why = "lost them" end
    local st = peer.st
    if not why and st then
        if st.dead then why = "they died"
        elseif st.car then why = "they got in a vehicle"
        elseif meds.worth(job.da, st) <= 0 then why = "they don't need it any more" end
    end
    if not why and not meds.has(job.da) then why = "the item is gone" end
    if why then stop_job(why); return end
    local t = os.clock() - job.t0
    if t >= job.secs then finish_job(); return end
    tm.hint(key, "Treating " .. job.name .. ": " .. meds.short(job.da) .. "   [H] cancel", t / job.secs)
end

-- what option o would do for them, as the menu says it (down: it gets them up first)
local function does(o, st) return st.down and ("gets them up, " .. o.does) or o.does end

-- the menu's items for options opts: { da, name, count, does, secs, mat }
local function menu_items(opts, st)
    local paths, out = {}, {}
    for i, o in ipairs(opts) do paths[i] = o.da end
    local mats = meds.icons(paths)
    for i, o in ipairs(opts) do
        out[i] = { da = o.da, name = meds.short(o.da), count = o.count, does = does(o, st), secs = meds.use_secs(o.da),
                   mat = mats[o.da] }
    end
    return out
end

-- the middle with nothing pointed at: their name, their health and the icons of what ails them (the words if the
-- icons can't be shown)
local function menu_info(st)
    return { title = name():upper(), status = meds.status_words(st), fx = meds.status_fx(st),
             hp = (st.down and "DOWN   " or "") .. string.format("%d/%d", st.hp, st.max) }
end

local function open_menu(opts, st)
    local items = menu_items(opts, st)
    if tm.open(key, items, menu_info(st)) then
        ring = { items = items }
        sh.busy, sh.busy_t = key, os.clock()
        log.info("treat: menu up for " .. name() .. " (" .. #items .. " items)")
        return
    end
    -- (no radial menu: its class isn't loaded, or it couldn't be made) the best item, as a tap
    log.warn("treat: no treat menu, using the best item")
    start_job(opts[1])
end

-- each frame while it's up: what the items would do for them now (their condition moves), the middle with it
local function menu_tick(opts, st)
    sh.busy_t = os.clock()
    -- (their status and my options are the same tables till either moves, meds.options: nothing to redo this frame)
    if ring.st == st and ring.opts == opts then tm.tick(key, nil); return end
    ring.st, ring.opts = st, opts
    local now, sig = {}, { meds.status_words(st) }
    for _, o in ipairs(opts) do now[o.da] = o end
    for _, it in ipairs(ring.items) do
        local o = now[it.da]
        it.does, it.count = o and does(o, st) or nil, o and o.count or it.count
        sig[#sig + 1] = it.does or "-"
    end
    sig = table.concat(sig, "|")
    local changed = sig ~= ring.sig
    ring.sig = sig
    tm.tick(key, changed and menu_info(st) or nil)
end

-- the item picked in the menu: used, when it still helps
local function use_picked(it, opts)
    for _, o in ipairs(opts) do
        if o.da == it.da then start_job(o); return end
    end
    notify.show(name() .. " doesn't need the " .. it.name .. " any more.", "info", card("treat.do"), true)
end

-- the giver's side, each frame: claim the target, the line under the crosshair, read H (tap: the best item, held:
-- the menu)
local function give_tick(dt, here)
    if job then job_tick(dt); return end
    local st = heard() and peer.st or nil
    local d, off
    -- (another copy treating its player or with the menu up: H is theirs till it ends; a copy that went without
    -- ending it lets go)
    if sh.busy and sh.busy ~= key and os.clock() - (sh.busy_t or 0) > BUSY_MAX_S then sh.busy = nil end
    local free = sh.busy == nil or sh.busy == key
    -- (nothing ails them: no item helps, so no aim maths either - it runs every frame)
    if free and here and st and not st.car and meds.ails(st) and not me_busy() then d, off = aim() end
    local reach, deg = ring and KEEP_CM or REACH_CM, ring and KEEP_DEG or AIM_DEG
    if d and d <= reach and off <= deg then
        local c = sh.cand[key]
        if not c then c = {}; sh.cand[key] = c end
        c.s, c.t = off + d / 50, os.clock()
    else
        sh.cand[key] = nil
    end
    local mine = sh.cand[key] ~= nil and (ring ~= nil or chosen())
    local opts = mine and meds.options(st) or nil
    if not (opts and opts[1]) then
        close_menu()
        tm.hint(key, nil)
        press, armed = 0.0, false
        return
    end
    local held = key_held()
    if ring then
        if held then menu_tick(opts, st); return end
        local it = close_menu()
        press, armed = 0.0, true
        if it then use_picked(it, opts) end
        return
    end
    tm.hint(key, "[H]  Treat " .. name())
    if not held then
        -- a tap: the best item at once
        if armed and press > 0 then start_job(opts[1]); return end
        armed, press = true, 0.0
    elseif armed then
        press = press + dt
        if press >= HOLD_S then press = 0.0; open_menu(opts, st) end
    end
end

-- their treatment of me: the bar while it runs
local bar_in = 0.0
local function show_incoming(dt)
    local j = peer.job
    if not j then return end
    local t = os.clock() - j.t0
    if t > j.secs + 3 then peer.job = nil; notify.clear(card("treat.me")); return end
    bar_in = bar_in - dt
    if bar_in > 0 then return end
    bar_in = PROMPT_S
    notify.show(name() .. " is treating you.", "info", card("treat.me"), true,
        { title = meds.short(j.da):upper() .. " FROM " .. name():upper(), progress = math.min(1, t / j.secs),
          sticky = true, quiet = true })
end

-- why their item can't work on me now (nil: it can); down, only what heals gets me up (their prompt offers nothing else)
local function cant_take(da)
    local p = game.player()
    if not util.valid(p) then return "no player" end
    local dead = false
    pcall(function() dead = p["PlayerDead?"] == true end)
    if dead then return "dead" end
    if not meds.is_med(da) then return "unknown item" end
    if downed._shared.down then return not meds.heals(da) and "down" or nil end
    if not meds.helps(da) then return "not needed any more" end
    return nil
end

local function refuse(s, id, da, why, back)
    stats.refused = stats.refused + 1
    back:send(string.format("R %s %s no %s", s, id, (why:gsub(" ", "_"))))
    log.info("treat: " .. name() .. "'s " .. da .. " not taken: " .. why)
end

-- T from them: their item, used up on their side, applied to me here (m: their First Aid multiplier)
local function take(s, id, da, m)
    local k = s .. " " .. id
    if applied[k] then return end
    local scale = (tonumber(m) or 1.0) / meds.first_aid()
    local why = cant_take(da)
    if not why and os.clock() - last_in < MIN_GAP_S then why = "too soon" end
    peer.job = nil
    notify.clear(card("treat.me"))
    -- (answered once: a T sent again after a lost ack gets nothing more, not a second refusal or refund)
    applied[k] = true
    if why then refuse(s, id, da, why, sure); return end
    last_in = os.clock()
    if downed._shared.down then
        -- (downed.lua gets me up at its REVIVE_HP; the item works from there)
        downed.revive_from(name())
        sh.up[#sh.up + 1] = { da = da, by = name(), t = os.clock(), s = s, id = id, back = sure, scale = scale }
        return
    end
    local ok, what = meds.apply(da, scale)
    stats.got = stats.got + 1
    sure:send(string.format("R %s %s ok %s", s, id, (((ok and what) or "-"):gsub(" ", "_"))))
    notify.show(name() .. " used " .. meds.short(da) .. " on you" .. (ok and what and (": " .. what) or "") .. ".", "good",
        card("treat.got"), true)
    log.info("treat: " .. name() .. " used " .. da .. " on me: " .. tostring(what))
end

-- R from them: what my item did there
local function answer(s, id, res, what)
    if s ~= sess then return end
    local w = waiting[tonumber(id)]
    if not w then return end
    waiting[tonumber(id)] = nil
    what = (what or ""):gsub("_", " ")
    if res == "ok" then
        notify.show(w.name .. ": " .. ((what ~= "" and what ~= "-") and what or meds.short(w.da) .. " used") .. ".", "good",
            card("treat.do"), true)
        return
    end
    local back = meds.give_back(w.da)
    if back then stats.back = stats.back + 1 end
    notify.show(w.name .. " couldn't take the " .. meds.short(w.da) .. " (" .. what .. ")"
        .. (back and " - it's back in your inventory." or " - and it couldn't be given back."), "warn", card("treat.do"), true)
    log.info("treat: " .. w.name .. " refused " .. w.da .. " (" .. what .. "), given back: " .. tostring(back))
end

local function apply_sure(p)
    local s, id, da, m = p:match("^T (%S+) (%d+) (/[%w_/%.%-]+) ?([%d%.]*)$")
    if s then take(s, id, da, m); return end
    local s2, id2, res, what = p:match("^R (%S+) (%d+) (%a+) ?(%S*)$")
    if s2 then answer(s2, id2, res, what) end
end

local function apply_live(p)
    local kind, rest = p:match("^(%u) (.*)$")
    if kind == "S" then
        -- (the same line again keeps the same table: what's worked out from it, meds.options and the menu, holds)
        if rest ~= peer.line or not peer.st then peer.st, peer.line = meds.parse_status(rest), rest end
        peer.heard = os.clock()
    elseif kind == "P" then
        local id, da, secs = rest:match("^(%d+) (/[%w_/%.%-]+) ([%d%.]+)$")
        if id then peer.job = { id = id, da = da, secs = math.max(0.5, tonumber(secs)), t0 = os.clock() } end
    elseif kind == "C" then
        if peer.job and peer.job.id == rest then peer.job = nil; notify.clear(card("treat.me")) end
    end
end

local function sure_safe(p) util.safe(apply_sure, "treat.sure", p) end
local function live_safe(p) util.safe(apply_live, "treat.live", p) end

-- items that came while I was down (any copy's, in sh.up): once I'm up (downed.lua) each works; still down after
-- UP_WAIT_S (the host turned revive off, I gave up meanwhile) or dead: not used, so it goes back to them
local function up_tick()
    local ups = sh.up
    if #ups == 0 then return end
    local down = downed._shared.down
    for n = #ups, 1, -1 do
        local u = ups[n]
        if not down then
            table.remove(ups, n)
            local why = cant_take(u.da)
            if why then
                refuse(u.s, u.id, u.da, why, u.back)
            else
                local ok, what = meds.apply(u.da, u.scale)
                stats.got = stats.got + 1
                what = "got up" .. (ok and what and (", " .. what) or "")
                u.back:send(string.format("R %s %s ok %s", u.s, u.id, (what:gsub(" ", "_"))))
                notify.show(u.by .. " got you up with " .. meds.short(u.da) .. ".", "good", "treat.got." .. u.by, true)
            end
        elseif os.clock() - u.t > UP_WAIT_S then
            table.remove(ups, n)
            refuse(u.s, u.id, u.da, "still down", u.back)
        end
    end
end

local say_in = 0.0
local function say(here, dt)
    say_in = say_in - dt
    if not here or say_in > 0 then return end
    say_in = SAY_GAP_S / 2
    local line = meds.status_line()
    local t = os.clock()
    if not line then return end
    if (line ~= said and t - said_at >= SAY_GAP_S) or t - said_at >= SAY_AGAIN_S then
        said, said_at = line, t
        live:send("S " .. line)
    end
end

function treat.tick(dt)
    if not on then return end
    local here = same_world() == true
    sure:pump(sure_safe)
    live:pump(live_safe)
    say(here, dt)
    if not here then
        if job then stop_job("they left", true) end
        sh.cand[key] = nil
        close_menu()
        tm.hint(key, nil)
    end
    util.safe(give_tick, "treat.give", dt, here)
    show_incoming(dt)
    util.safe(up_tick, "treat.up")
    local t = os.clock()
    for id, w in pairs(waiting) do
        if t - w.t > ANSWER_S then waiting[id] = nil; log.info("treat: no answer from " .. w.name .. " for " .. w.da) end
    end
end

-- their health for the bar under their name tag: 0-1 (nil: not known, or dead)
function treat.health()
    local st = on and heard() and peer.st
    if not st or st.dead then return nil end
    return math.max(0, math.min(1, st.hp / st.max))
end

-- whether my treat menu is up for this copy's player (their name tag would draw across it)
function treat.menu_up() return ring ~= nil end

function treat.status()
    return string.format("treat: %s, gave %d, got %d, stopped %d, refused %d, given back %d",
        not on and "off" or (job and "treating" or (heard() and "they can be treated" or "no word from them")),
        stats.gave, stats.got, stats.stopped, stats.refused, stats.back)
end

-- my world goes (a load, a respawn) or co-op stops. Their items waiting for me to get up were never used: back to them.
-- Mine still unanswered are forgotten, not given back: after a load my inventory is the save's, which may hold the
-- item again already.
local function forget()
    stop_job("world changed", true, true)
    close_menu(true)
    sh.cand[key] = nil
    for n = #sh.up, 1, -1 do
        local u = sh.up[n]
        if u.back == sure then table.remove(sh.up, n); refuse(u.s, u.id, u.da, "world changed", sure) end
    end
    notify.clear(card("treat.me"))
    peer, waiting, said, said_at = {}, {}, nil, -math.huge
    press, armed = 0.0, false
end

function treat.stop()
    stop_job("co-op stopped", true)
    close_menu()
    tm.hint(key, nil)
    forget()
end

-- c: config (treat = false turns it off on this PC); same_world_fn: this copy's player is in my world
function treat.init(c, same_world_fn)
    same_world = same_world_fn or same_world
    on = not (c and c.treat == false)
    sure = sure or events.reliable("treat", 16)
    live = live or events.new("treat.live", 8, 4)
    -- (T and R are about the players' own characters, which no join save holds: taken across the join cut while fresh)
    sure.past_cut = function(p) return p:match("^[TR] ") ~= nil end
    game.on_world_reset(forget)
    meds.init()
    tm.init()
    log.info("treat: " .. (on and "ready" or "off"))
end

treat._consts = { REACH_CM = REACH_CM, KEEP_CM = KEEP_CM, AIM_DEG = AIM_DEG, HOLD_S = HOLD_S, MIN_GAP_S = MIN_GAP_S,
                  ANSWER_S = ANSWER_S }
treat._shared = sh

return treat
