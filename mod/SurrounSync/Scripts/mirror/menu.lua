-- Logic behind the CO-OP tab: hosting, joining, requests, passwords, updates and bug reports.

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local link = require("mirror.link")
local notify = require("mirror.notify")
local session = require("mirror.session")
local page = require("mirror.menu_backups")
local journal_tab = require("mirror.journal_tab")
local quickchat = require("mirror.quickchat")
local instance = require("mirror.instance")
local perf = require("mirror.perf")

local menu = {}

local STEAM_BASE = 76561197960265728

local cfg
local want_host, want_join = false, nil
local pending_join = false
local wait_since, wait_told, wait_who = nil, nil, nil
local wait_why = nil   -- the "can't reach the host" reason last shown (reach_why)
local request_nag = {}
local request_seen_at = {}

local phase1
local function p1() phase1 = phase1 or require("mirror.phase1"); return phase1 end
-- backups (co-op's and a Realm character's) are restored only with nothing open: no co-op, no Realm session
local function can_restore() return p1().can_switch() and not require("mirror.slotguard").log_exists() end

local function my_role() return p1().started() end

local function to_steamid(code)
    code = (code or ""):gsub("%s", "")
    if not code:match("^%d+$") then return nil end
    local n = math.tointeger(tonumber(code))
    if not n or n <= 0 then return nil end
    if n < 4294967296 then n = STEAM_BASE + n end
    if n < STEAM_BASE then return nil end
    return string.format("%d", n)
end

local password = ""
local function accepted_path() return link.dir() .. "\\mirror_session_accepted.txt" end
local function accepted_ids()
    local t, f = {}, io.open(accepted_path(), "r")
    if f then for id in f:lines() do t[id] = true end; f:close() end
    return t
end
local function set_accepted(t)
    local f = io.open(accepted_path(), "w")
    if f then for id in pairs(t) do f:write(id, "\n") end; f:close() end
end
local function host(realm)
    local r = my_role()
    if r == "host" then notify.show("You're already hosting.", "info"); return end
    if r and not p1().can_switch() then
        notify.show("Leave the host's world first, then you can host.", "info")
        return
    end
    -- hosting from a leftover co-op save would make the game save into it outside a session
    if session.stray_coop() then session.offer_own_save(); return end
    p1().init(cfg, "host")
    set_accepted({})
    link.bridge_cmd("password " .. password)
    -- (a Realm says its own "You're hosting <Realm>... REALMS tab": the co-op line came first and pointed at CO-OP)
    if realm then return end
    notify.show("You're hosting" .. (password ~= "" and " with a password" or "") .. ". Friends join you from the CO-OP tab of their handbook (J).", "good")
end

local joined_peer = nil
local sent_password = ""
local joining_realm = nil   -- the Realm's name while asking to join one (its own words in the messages)
local function join(steamid, who, realm_name)
    session.realm_guest(nil)   -- (menu.realm_join arms the Realm again after this)
    joining_realm = realm_name
    local r = my_role()
    if r == "host" then
        if not p1().can_switch() then
            notify.show("Someone is in your world. They need to leave before you can join someone else.", "bad")
            return
        end
        r = nil
    end
    if instance.duplicate() then
        notify.show("This game is already running from the same folder, so joining is blocked. "
            .. "Run a second game from a separate install.", "bad")
        return
    end
    if r == "guest" then
        if session.state() ~= "idle" then
            notify.show("You're already in co-op.", "info")
            return
        end
        -- same host again: re-ask unless they already let us in (after a decline or no answer the request was
        -- dead, and entering their world without an accept would just wait on a link that isn't there)
        local same = not steamid or steamid == "" or steamid == joined_peer
        if same and (password ~= sent_password or not p1().connected()) then
            sent_password = password
            link.set_join_password(password)
            link.bridge_cmd("join " .. tostring(joined_peer or 0) .. (password ~= "" and (" " .. password) or ""))
            pending_join = true
            wait_since, wait_told, wait_why = os.clock(), nil, nil
            notify.show("Asking " .. (who or link.peer_name()) .. " again...", "info", "join_wait")
            return
        end
        if not steamid or steamid == "" or steamid == joined_peer then session.request_toggle(); return end
    end
    joined_peer = steamid
    sent_password = password
    link.set_join_password(password)
    p1().init(cfg, "guest", steamid)
    pending_join = true
    wait_since, wait_told, wait_who, wait_why = os.clock(), nil, who, nil
    notify.show(realm_name and ("Asked " .. (who or "the host") .. " to let you into " .. realm_name .. " - waiting...")
        or ("Asked " .. (who or "the host") .. " to join - waiting for them to accept..."), "info", "join_wait")
end

local stopping = nil
local function stop_hosting(message)
    if my_role() ~= "host" then notify.show("You're not hosting.", "info"); return end
    if stopping then notify.show("Stopping - one moment.", "info"); return end
    stopping = { t = 0.0 }
    p1().say_bye()
    session.save_now()
    log.info("menu: stop hosting - guest told, world saving")
    notify.show(message or "Stopping the session: saving your world and sending your friend home...", "info")
end
local function stopping_tick(dt)
    if not stopping then return end
    stopping.t = stopping.t + dt
    local w = p1().peer_where()
    local guest_in = w == "joined" or w == "loading" or w == "arriving" or w == "leaving"
    if guest_in and stopping.t < 15 then return end
    if stopping.t < 1.5 then return end
    if guest_in then log.warn("menu: stop hosting - the guest didn't leave within 15 s (unreachable?) - stopping anyway") end
    p1().stop()
    session.forget_hosted()
    local why = stopping.why
    stopping = nil
    notify.show(why or "You stopped hosting. Your world is saved.", why and "info" or "good")
end

local function leave()
    if my_role() == "guest" and session.state() == "joined" then session.request_toggle()
    else notify.show("You're not in someone else's world.", "info") end
end

-- Home after a leave: the link to the host ends too (2026-10-29: the CO-OP tab still said "connected to" the host),
-- once the host has read every reliable message this game sent - a take it never read would leave the item on both
-- sides. A host that stays silent doesn't hold it forever.
local LEAVE_LINK_MIN, LEAVE_LINK_MAX = 3, 60
local function leave_link_tick()
    local home = session.home_since and session.home_since()
    if not home or my_role() ~= "guest" or pending_join then return end
    local waited = os.clock() - home
    if waited < LEAVE_LINK_MIN then return end
    -- (door code changes too: a code set just before leaving, the host still paused, would be gone)
    local left = require("mirror.events").unconfirmed() + require("mirror.doorlock").unconfirmed()
        + require("mirror.vehlock").unconfirmed()
    if left > 0 and waited < LEAVE_LINK_MAX then return end
    session.forget_home()
    if left > 0 then log.warn("menu: home - " .. left .. " message(s) the host never confirmed; disconnecting after " .. LEAVE_LINK_MAX .. " s")
    else log.info("menu: home and everything confirmed by the host - disconnecting") end
    p1().stop()
end

-- stop asking to join (the request is still waiting for the host): the REALMS tab's CANCEL on a pending Realm join
local function cancel_join(message)
    if my_role() ~= "guest" or session.state() ~= "idle" then return end
    p1().stop()
    pending_join, wait_since, wait_told, wait_why = false, nil, nil, nil
    session.realm_guest(nil)
    log.info("menu: stopped asking to join" .. (message and " (no answer)" or ""))
    notify.show(message or "You stopped asking to join.", "info", "join_wait")
end
-- A request nobody answers stops by itself: a host who comes back much later must not take us in unasked
-- (a co-op request still waiting after 13 min was accepted into a Realm, 2026-10-28)
local JOIN_EXPIRE = 120
-- the host can't be reached at all (the bridge's "reach fail <n>": Steam's P2P session error): said at once and in
-- the reminders, instead of "waiting for them to accept" (audit 2026-11-10)
local REACH_WHY = {
    [1] = "%s's game isn't answering - they may have stopped hosting or closed the game",
    [2] = "Steam won't let this PC connect to %s",
    [3] = "Steam isn't connected on one of the two PCs - check both are online in Steam",
    [4] = "Steam couldn't reach %s in time - a firewall, VPN or antivirus can block it",
}
local function reach_why(who)
    local code = (link.lobby() or {}).reach_fail
    local text = code and (REACH_WHY[code] or REACH_WHY[4])
    return text and text:format(who) or nil
end

local function copy_code(code)
    if not code then return end
    -- the bridge runs clip.exe off the game thread (io.popen("clip") here froze the game for a second)
    local ok = link.bridge_cmd("clip " .. code)
    notify.show(ok and ("Your friend code " .. code .. " was copied. Send it to your friend.") or
        ("Your friend code: " .. code), "good")
end

-- "Ann, Bob (connecting)" - every other player the bridge knows
local function players_text(l, only_guests)
    local out = {}
    for _, p in ipairs((l and l.players) or {}) do
        if not (only_guests and p.slot == 0) then
            out[#out + 1] = p.name .. (p.state == "connecting" and " (connecting)" or p.state == "lost" and " (no signal)" or "")
        end
    end
    if #out == 0 and l and l.peer then out[1] = l.peer.name .. (l.peer.connected and "" or " (connecting)") end
    return #out > 0 and table.concat(out, ", ") or nil
end

-- The Realm this game plays right now, if any. A Realm runs on the co-op session, so without this the CO-OP tab
-- showed it as "In K3YBOARD32's world" with LEAVE CO-OP (user, 2026-10-30).
local function current_realm()
    local r = my_role()
    if r == "host" then
        local name = require("mirror.realmplay").hosting()
        return name and { name = name, hosting = true } or nil
    end
    local id = r == "guest" and session.realm_joined and session.realm_joined()
    if not id then return nil end
    local realm = require("mirror.realm")
    local found = realm.find and realm.find(id)
    return { name = (found and found.name) or (realm.code and realm.code(id)) or "the Realm", hosting = false }
end

local function status_text()
    local r, l = my_role(), link.lobby()
    if not r then
        return "Not in co-op. Host so friends can join you, or join a friend below."
    end
    if r == "host" then
        local names = players_text(l)
        return names and ("Hosting - " .. names) or "Hosting - waiting for a friend to join"
    end
    local st = session.state()
    if st == "joined" then
        local others = players_text(l, true)
        return "In " .. link.peer_name() .. "'s world" .. (others and (" with " .. others) or "") .. " - Leave takes you back to yours"
    end
    if st ~= "idle" then return "Joining " .. link.peer_name() .. "..." end
    if p1().connected() then return "Connected to " .. link.peer_name() .. " - Join enters their world" end
    return "Looking for the host..."
end

-- the MODS tab: the other side's running mods (a guest: the host's; the host: its first guest's)
local function mods_peer()
    local r = my_role()
    if not r then return nil end
    local compat = require("mirror.compat")
    local set = compat.peer_mods and compat.peer_mods()
    if not set then return nil end
    return { set = set, who = link.peer_name() or (r == "guest" and "the host" or "your friend"), kind = compat.kind, host = r == "guest" }
end
local function mods_restart_note()
    notify.show("Restart the game to load your mod changes (mods only load when the game starts)."
        .. (my_role() and " You join again after it." or ""), "info", "mods_restart", true)
end

local function model()
    local l, r = link.lobby(), my_role()
    local steam = link.kind() == "steam"
    local m = { steam = steam, playing_slot = session.playing_slot() }
    m.hosts = {}
    local seen = {}
    for _, h in ipairs((l and l.hosts) or {}) do
        seen[h.id] = true
        m.hosts[#m.hosts + 1] = { id = h.id, name = h.name, label = h.name, joinable = true }
    end
    local PROTO = tostring(require("mirror.version").PROTOCOL)
    for _, sv in ipairs((l and l.servers) or {}) do
        if not seen[sv.id] then
            local tags, ok = { "public", sv.players }, true
            if sv.locked then tags[#tags + 1] = "password" end
            local have, max = tostring(sv.players):match("^(%d+)/(%d+)$")
            if have and tonumber(have) >= tonumber(max) then tags[#tags + 1] = "full"; ok = false end
            if sv.proto ~= "?" and sv.proto ~= PROTO then tags[#tags + 1] = "other version"; ok = false end
            m.hosts[#m.hosts + 1] = { id = sv.id, name = sv.name, label = sv.name .. " (" .. table.concat(tags, ", ") .. ")", joinable = ok }
        end
    end
    m.public_state = r == "host" and l and l.public or nil
    -- a join request the host hasn't accepted (or declined) is not co-op yet: keep the friends list and the
    -- code box so the player can ask again or join someone else (it used to switch to just the chat)
    local asking = r == "guest" and session.state() == "idle" and not p1().connected()
    m.show_voice = r ~= nil and not asking
    m.voice_label, m.voice_vol = require("mirror.voice").label()
    if l and l.voice == "talking" then m.voice_label = "VOICE: TALKING" end
    m.in_coop = r ~= nil and not asking
    -- the host's KICK buttons: every guest the bridge knows
    m.guests = {}
    if r == "host" and l then
        for _, p in ipairs(l.players or {}) do
            if p.slot ~= 0 then m.guests[#m.guests + 1] = { id = p.id, name = p.name } end
        end
        if #m.guests == 0 and l.peer then m.guests[1] = { id = l.peer.id, name = l.peer.name } end
    end
    m.settings = require("mirror.hostrules").rows()
    m.my_settings = require("mirror.mysettings").rows()
    m.settings_editable = require("mirror.hostrules").can_edit()
    m.settings_note = require("mirror.hostrules").note()
    if steam then
        m.me = l and ("Signed in as " .. (l.name or "?")) or
            "The Steam connection isn't running. Make sure Steam is running and your antivirus isn't blocking SurrounSyncBridge."
        m.code = l and l.code or nil
    else
        m.me = "One-PC test mode: both games talk through files on this PC."
    end
    m.status = status_text()
    local who = link.peer_name()
    -- A Realm is fully separate from co-op (user, 2026-10-30): while in one this page shows no session and has no
    -- controls - the Realm's hosting, players, chat, teleports and leave are on the REALMS tab
    local rlm = current_realm()
    m.realm_session = rlm ~= nil
    if rlm then
        m.headline, m.detail = "NOT IN CO-OP", "You're playing a Realm - it has everything on the REALMS tab."
        m.status = m.detail
    elseif not r then
        m.headline, m.detail = "NOT IN CO-OP", "Host a game so friends can join you, or join a friend who is hosting."
    elseif r == "host" then
        local names = players_text(l)
        local n = l and l.players and #l.players or (l and l.peer and 1 or 0)
        local most = l and l.slots or require("mirror.version").MAX_PLAYERS - 1   -- friends that fit
        m.headline = "HOSTING" .. (n > 0 and string.format(" (%d/%d)", n + 1, most + 1) or "")
        m.detail = names and (names .. (n == 1 and " is here." or " are here.")) or "Waiting for friends to join (up to " .. most .. ")."
    elseif session.state() == "joined" then
        m.headline = "IN " .. who:upper() .. "'S WORLD"
        m.detail = "Leave any time - your character goes home with everything you have."
    elseif session.state() ~= "idle" then
        m.headline, m.detail = "JOINING " .. who:upper() .. "...", "Saving your game and loading their world."
    else
        m.headline = p1().connected() and ("CONNECTED TO " .. who:upper()) or "LOOKING FOR THE HOST..."
        m.detail = "Choose JOIN to enter their world."
    end
    m.requests = (r == "host" and not rlm and l and l.requests) or {}
    m.allowed = (r == "host" and not rlm and l and l.allowed) or 0
    m.show_host = not rlm and (r == nil or (r == "guest" and session.state() == "idle"))
    m.show_join_local = not rlm and ((not steam and r ~= "host") or (r == "guest" and session.state() == "idle"))
    m.show_leave = not rlm and r == "guest" and session.state() == "joined"
    m.show_stop = not rlm and r == "host"
    m.show_chat = m.in_coop and not rlm
    m.password_on = r == "host" and l and l.password or false
    m.chat = require("mirror.chat").recent(3)
    m.tp = require("mirror.teleport").pending()
    m.update = l and l.update or nil
    m.show_report = steam
    m.host_gone = r == "guest" and session.host_gone() ~= nil
    return m
end

local function join_code(txt)
    local id = to_steamid(txt)
    if id then join(id, "code " .. txt:gsub("%s", ""))
    else notify.show("That code doesn't look right. Use the number shown in your friend's co-op menu.", "bad") end
end

-- the update prompt: stays (and comes back after a load) until ACCEPT; shown a few s into the world
local upd = { accepted = false, player_since = nil }
local report_asked_at, report_seen = nil, nil
local errors_told, errors_told_at = 0, -1000
local function update()
    local l = link.lobby()
    if l and l.update_by == "launcher" then
        notify.show("Close the game and open the SurrounDead Mod Launcher: it installs SurrounSync " .. tostring(l.update) .. ".", "good")
    elseif link.bridge_cmd("update") then
        notify.show("The SurrounSync updater is open - it installs the update when you close the game.", "good")
    else
        notify.show("Updates need the Steam connection. Run SurrounSync Setup from the Start menu instead.", "bad")
    end
end
local function send_report(message)
    message = tostring(message or ""):gsub("\r", ""):gsub("[%z\1-\9\11-\31]", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #message > 1500 then message = message:sub(1, 1500) end
    if report_asked_at then
        notify.show("A bug report is already being sent - you'll see here when it's done.", "info")
        return
    end
    if not link.bridge_cmd(message ~= "" and ("report " .. message) or "report") then
        notify.show("Bug reports need the Steam connection. Run SurrounSync Setup -> BUG REPORT instead.", "bad")
        return
    end
    report_asked_at = os.clock()
    notify.show("Saving a bug report and sending it to the SurrounSync developer...", "info")
end
-- asks what went wrong first; SEND makes and sends the report with that message
local function report()
    if not require("mirror.names").ask({ title = "BUG REPORT - ANYTHING ELSE TO ADD?", multiline = true, ok = "SEND", clear = false,
                                         hint = "What happened, and what were you doing just before? (optional - logs and any crash dump go with it)",
                                         done = send_report }) then
        send_report("")
    end
end
local function watch_release()
    local l = link.lobby()
    local in_game = util.valid(game.player())
    upd.player_since = in_game and (upd.player_since or os.clock()) or nil
    if l and l.update and not upd.accepted and upd.player_since and os.clock() - upd.player_since > 5 then
        local names = require("mirror.names")
        if not names.asking() then
            local i18n = require("mirror.i18n")
            names.ask({ title = i18n.t("update_title", l.update),
                        message = i18n.t(l.update_by == "launcher" and "update_msg_launcher" or "update_msg"),
                        ok = i18n.t("update_ok"), clear = false, cancel = false, cursor = true,
                        done = function() upd.accepted = true; update() end })
        end
    end
    local r = l and (l.report or l.report_error)
    if r and r ~= report_seen then
        local first = report_seen == nil and report_asked_at == nil
        report_seen = r
        if not first then
            report_asked_at = nil
            if l.report and l.report_sent == "ok" then
                notify.show("Bug report sent to the SurrounSync developer (a copy is on your desktop). Tell them what "
                    .. "you were doing when it went wrong.", "good")
            elseif l.report then
                local why = (l.report_sent or ""):match("^failed:(.*)$")
                notify.show("Bug report saved on your desktop: " .. (l.report:match("[^\\]+$") or l.report)
                    .. (why and (" - couldn't send it (" .. why .. ")") or "") .. ". Send it to the SurrounSync developer.",
                    why and "bad" or "good")
            else
                notify.show("Couldn't save the bug report (" .. l.report_error .. "). Run SurrounSync Setup -> BUG REPORT.", "bad")
            end
        end
    elseif report_asked_at and os.clock() - report_asked_at > 180 then
        report_asked_at = nil
        notify.show("The bug report didn't come back. Run SurrounSync Setup -> BUG REPORT instead.", "bad")
    end
    local n = util.error_count()
    if n > errors_told and os.clock() - errors_told_at > 600 and util.valid(game.player()) then
        errors_told, errors_told_at = n, os.clock()
        notify.show("SurrounSync hit a problem. If something isn't working: J -> CO-OP -> BUG REPORT, and send it in.", "info")
    end
end

local bridge_dead_for, bridge_warned, bridge_check_in = 0.0, false, 0.0
local bridge_restarted_at = nil
-- out of co-op a bridge that stopped (Steam not up yet at the game's start) is started again too, less often each
-- time: it used to come back only in a session, so the CO-OP tab said "isn't running" until the game restarted
local IDLE_RETRY_S, IDLE_RETRY_MAX_S = 30, 240
local idle_tries = 0
local function idle_wait(tries) return tries == 0 and 0 or math.min(IDLE_RETRY_S * 2 ^ (tries - 1), IDLE_RETRY_MAX_S) end
local BRIDGE_WHY = {
    nosteam = "SurrounSyncBridge couldn't reach Steam. Make sure Steam is running and signed in - SurrounSync keeps trying.",
    nolog = "SurrounSyncBridge didn't start - your antivirus may have blocked or removed it. Allow "
        .. "ue4ss\\Mods\\SurrounSync\\bridge\\SurrounSyncBridge.exe or repair with SurrounSync Setup.",
}

local function answer(cmd, id, name)
    if not link.bridge_cmd(cmd .. " " .. id) then notify.show("Couldn't reach the Steam connection.", "bad"); return end
    local said = { accept = " can join now.", allow = " can join now - and always will without asking.",
                   decline = " was turned away." }
    -- (a name, never a raw id: from the request when the caller has none - kit 2026-10-28 showed "1002 can join now")
    if not name or name == tostring(id) then
        name = nil
        for _, q in ipairs((link.lobby() or {}).requests or {}) do
            if tostring(q.id) == tostring(id) and q.name and q.name ~= tostring(q.id) then name = q.name end
        end
        name = name or "The player"
    end
    -- (in the request's card: it turns into the answer)
    notify.show((name or id) .. said[cmd], cmd == "decline" and "info" or "good", "join_req_" .. tostring(id))
    local t = accepted_ids(); t[tostring(id)] = cmd ~= "decline" or nil; set_accepted(t)
end
local seen_requests, last_kick, last_joinerror = {}, nil, nil
local slots_sent_at = nil
local kicked_by_me = {}       -- ids the host removed with KICK (the bridge also kicks players who flood it)
local function kick(id, name)
    if not link.bridge_cmd("kick " .. id) then notify.show("Couldn't reach the Steam connection.", "bad"); return end
    kicked_by_me[tostring(id)] = true
    local t = accepted_ids(); t[tostring(id)] = nil; set_accepted(t)
    log.info("menu: kicked " .. tostring(name) .. " (" .. tostring(id) .. ")")
end
local JOIN_ERRORS = {
    needpass = "This host needs a password. Type it in the PASSWORD box (CO-OP tab) and join again.",
    badpass = "Wrong password. Check it with the host and join again.",
    blocked = "Too many wrong passwords. The host has to host again before you can retry.",
    declined = "The host declined your request to join.",
    full = "That game is full. Try again when someone leaves.",
    kicked = "The host removed you from their game.",
    busy = "That player is in someone else's game right now, not hosting. Join again once they host.",
}
local function watch_requests()
    local l = link.lobby()
    if l and l.joinerror ~= last_joinerror then
        last_joinerror = l.joinerror
        if l.joinerror and JOIN_ERRORS[l.joinerror] then
            notify.show(JOIN_ERRORS[l.joinerror], "bad", "join_wait")
            pending_join, wait_since = false, nil
            -- (a refused Realm join: the next join of this host - Ctrl+F10 skips join() - is a co-op one again)
            if session.state() == "idle" then session.realm_guest(nil) end
            -- removed by the host: straight home with everything (no "wait for the host?" choice)
            if l.joinerror == "kicked" and my_role() == "guest" then session.go_home_now() end
        end
    end
    -- MAX PLAYERS (host rule): the bridge forgets it when it restarts, so keep it in line with the lobby file
    local want_slots = (tonumber(require("mirror.hostrules").my_value("players")) or require("mirror.version").MAX_PLAYERS) - 1
    if l and l.slots and l.slots ~= want_slots and os.clock() - (slots_sent_at or -100) > 3 then
        slots_sent_at = os.clock()
        link.bridge_cmd("slots " .. want_slots)
        log.info("menu: max players " .. (want_slots + 1))
    end
    if not (l and my_role() == "host") then return end
    local joins = require("mirror.hostrules").my_value("joins")
    -- hosting a Realm: its members are let in (their membership is the invitation); anyone else asks on the
    -- REALMS tab, not the CO-OP tab
    local rp = require("mirror.realmplay")
    local realm_name = rp.hosting and rp.hosting()
    local now_ids = {}
    for _, q in ipairs(l.requests or {}) do
        now_ids[q.id] = true
        -- Steam only names your friends; the joining player sends their name a moment after asking
        local name = (q.name and q.name ~= "Someone" and q.name ~= tostring(q.id)) and q.name or nil
        if not seen_requests[q.id] and accepted_ids()[tostring(q.id)] then
            link.bridge_cmd("accept " .. q.id)
            log.info("menu: " .. (name or q.id) .. " rejoined - accepted earlier this session")
        elseif not request_nag[q.id] then
            request_seen_at[q.id] = request_seen_at[q.id] or os.clock()
            if name or os.clock() - request_seen_at[q.id] > 2 then
                log.info("menu: join request from " .. (name or "?") .. " (" .. q.id .. ")" .. (q.friend and " (friend)" or ""))
                request_nag[q.id] = os.clock()
                if realm_name and rp.is_member(q.id) then
                    log.info("menu: a member of the Realm - let in without asking")
                    answer("accept", q.id, name or "A member")
                elseif joins == "all" or (joins == "friends" and q.friend) then
                    log.info("menu: let in without asking (JOIN REQUESTS: " .. joins .. ")")
                    answer("accept", q.id, name or "Someone")
                elseif realm_name then
                    notify.show((name or "Someone") .. " wants to join " .. realm_name .. " - open the handbook (J), REALMS tab, "
                        .. "and press ACCEPT or DECLINE.", "good", "join_req_" .. q.id, nil, { sticky = true })
                    if require("mirror.mysettings").on("joinsound") then notify.ping(2) end
                else
                    notify.show((name or "Someone") .. " wants to join your world - open the handbook (J), CO-OP tab, to ACCEPT or DECLINE.",
                        "good", "join_req_" .. q.id, nil, { sticky = true })
                    if require("mirror.mysettings").on("joinsound") then notify.ping(2) end
                end
            end
        elseif os.clock() - request_nag[q.id] > 30 then
            request_nag[q.id] = os.clock()
            notify.show((name or "Someone") .. " is still waiting to join - handbook (J), " .. (realm_name and "REALMS" or "CO-OP")
                .. " tab.", "good", "join_req_" .. q.id, nil, { sticky = true })
        end
    end
    -- a request that's gone (answered, given up, timed out): its card goes too, unless it shows the answer now
    for id in pairs(request_nag) do
        if not now_ids[id] then
            request_nag[id] = nil
            notify.clear("join_req_" .. id, true)
        end
    end
    for id in pairs(request_seen_at) do if not now_ids[id] then request_seen_at[id] = nil end end
    seen_requests = now_ids
    local k = l.kicked and l.kicked.id
    if k and k ~= last_kick then
        local t = accepted_ids(); t[tostring(k)] = nil; set_accepted(t)
        if kicked_by_me[tostring(k)] then
            notify.show(l.kicked.name .. " was removed from your world. They can't rejoin until you host again.", "info")
        else
            notify.show(l.kicked.name .. " was disconnected (sent too much data). They can't rejoin until you host again.", "bad")
        end
    end
    last_kick = k
end

local function warn_twice()
    notify.show("This game is already running from the same folder. Run a second game from a separate install.", "bad")
end

local function tick(dt)
    -- (each part timed on its own: "glue tick menu.lua" was 0.10-0.17 ms/frame and 45-74 ms at loads and joins,
    -- kit 2026-11-11, with nothing to say which part)
    perf.run("m.hostrules", util.safe, require("mirror.hostrules").tick, "hostrules.tick")
    perf.run("m.mysettings", util.safe, require("mirror.mysettings").tick, "mysettings.tick", dt)
    -- the rename / bug report box runs in single player too (it used to tick only in a co-op session,
    -- so SEND in a solo game did nothing)
    perf.run("m.names", util.safe, require("mirror.names").tick, "names.tick", dt)
    perf.run("m.instance", instance.tick, dt, warn_twice)
    bridge_check_in = bridge_check_in - dt
    local alive = nil
    if bridge_check_in <= 0 then bridge_check_in = 1.0; alive = link.bridge_alive() end
    if alive == false then
        bridge_dead_for = bridge_dead_for + 1.0
        local wait = my_role() and 30 or idle_wait(idle_tries)
        if bridge_dead_for >= 8 and (bridge_restarted_at or -1e9) < os.clock() - wait then
            bridge_restarted_at = os.clock()
            local extra = (my_role() == "host" and password ~= "") and { "password " .. password } or nil
            if link.restart_bridge(extra) then
                if my_role() then
                    log.warn("menu: the Steam connection (SurrounSyncBridge) stopped - restarted it")
                    notify.show("The connection program stopped - restarted it, reconnecting...", "info")
                else
                    idle_tries = idle_tries + 1
                    log.warn(string.format("menu: SurrounSyncBridge isn't running out of co-op - started it again (next try in %d s)",
                        idle_wait(idle_tries)))
                end
            end
        end
        if bridge_dead_for > 15 and not bridge_warned then
            bridge_warned = true
            local why = link.bridge_problem()
            log.warn("menu: SurrounSyncBridge isn't running (no lobby/status file for 15 s), its log says: " .. tostring(why or "nothing known"))
            notify.show(BRIDGE_WHY[why] or ("The Steam connection (SurrounSyncBridge) isn't running. Make sure Steam is running "
                .. "and your antivirus isn't blocking it - SurrounSync keeps trying."), "bad")
        end
    elseif alive then
        if bridge_warned then
            log.info("menu: SurrounSyncBridge is running again")
            notify.show("The Steam connection is back.", "good")
        end
        bridge_dead_for, bridge_warned, idle_tries = 0.0, false, 0
    end
    if not my_role() then perf.run("m.idle_link", link.idle_tick, dt); perf.run("m.notify", notify.tick, dt) end
    if bridge_check_in == 1.0 then watch_requests(); watch_release() end
    if want_host then want_host = false; host() end
    stopping_tick(dt)
    leave_link_tick()
    if want_join then
        local i = want_join; want_join = nil
        local h = ((link.lobby() or {}).hosts or {})[i]
        if h then join(h.id, h.name) else notify.show("Friend #" .. i .. " isn't hosting.", "info") end
    end
    if pending_join and wait_since and my_role() == "guest" and not p1().connected() then
        local t = os.clock()
        local who = wait_who or link.peer_name()
        local why = reach_why(who)
        if t - wait_since >= JOIN_EXPIRE then
            cancel_join(why and ("Couldn't reach " .. who .. " within 2 minutes (" .. why .. "). Stopped trying - join again any time.")
                or (who .. " didn't answer within 2 minutes - stopped asking. Ask again any time."))
        elseif why and why ~= wait_why then
            wait_why, wait_told = why, t
            log.warn("menu: can't reach " .. who .. " (Steam P2P error " .. tostring((link.lobby() or {}).reach_fail) .. ")")
            notify.show(why .. ". Still trying...", "bad", "join_wait")
        elseif t - (wait_told or wait_since) >= 20 then
            wait_told = t
            notify.show(why and (why .. ". Still trying (" .. math.floor(t - wait_since) .. " s)...")
                or ("Still waiting for " .. who .. " to " .. (joining_realm and "let you in"
                or "accept your request") .. " (" .. math.floor(t - wait_since) .. " s)..."), why and "bad" or "info", "join_wait")
        end
    end
    if pending_join and my_role() == "guest" and p1().connected() then
        if wait_since then
            notify.show(joining_realm and (link.peer_name() .. " let you in - loading " .. joining_realm .. "...")
                or (link.peer_name() .. " accepted - joining their world..."), "good", "join_wait")
            notify.ping(1)
        end
        wait_since = nil
        pending_join = false
        if session.state() == "idle" then session.request_toggle() end
    end
    perf.run("m.quickchat", util.safe, quickchat.tick, "quickchat.tick", dt)
    perf.run("m.journal", journal_tab.tick, dt)
end

-- Realms (realmplay.lua) host, join and stop through the same paths as the CO-OP tab
-- what Ctrl+H and Ctrl+1-3 do, and /host and /join too (chatcmd.lua)
function menu.key_host() want_host = true end
function menu.key_join(i) want_join = i end

function menu.realm_host() host(true) end
function menu.realm_join(steamid, who, realm_name) join(steamid, who, realm_name) end
function menu.realm_stop(why)
    -- (the co-op text said "sending your friend home" even when hosting a Realm alone)
    stop_hosting("Leaving the Realm: saving it. Anyone still in it keeps playing and hosts it next...")
    if stopping then stopping.why = why end
end
function menu.role() return my_role() end
-- the host's join requests waiting for an answer ({ id, name }), for the REALMS tab
function menu.requests()
    local l = my_role() == "host" and link.lobby() or nil
    return (l and l.requests) or {}
end
function menu.asking() return my_role() == "guest" and session.state() == "idle" and pending_join end
function menu.dev_host() host() end
function menu.dev_join() join(nil, nil) end
function menu.dev_stop() stop_hosting() end
function menu.dev_accept(id) answer("accept", id) end
function menu.dev_act(name) journal_tab.act(name) end
local function set_password(pw)
    password = tostring(pw or "")
    if my_role() == "host" then
        link.bridge_cmd("password " .. password)
        notify.show(password ~= "" and "Password set. Friends type it before joining." or "Password removed.", "good")
    else
        notify.show(password ~= "" and "Password kept: used when you host or join." or "No password.", "info")
    end
end
menu.dev_password = set_password

function menu.init(c)
    -- the guest's things must not land in another save of mine: send it home and stop
    session.on_host_world_change(function(how)
        if my_role() ~= "host" then return end
        if how == "menu" then
            -- no player ticks at the main menu (stopping_tick would wait until the next world): stop right
            -- here - the goodbye blob goes out before the bridge reads its stop command (15 vs 250 ms)
            if not stopping then p1().say_bye() end
            stopping = nil
            local had_guest = session.guest_in_world()
            p1().stop()
            session.forget_hosted()
            log.info("menu: left the save while hosting - hosting stopped")
            notify.show(had_guest and "You left your save, so you stopped hosting and your friend went home."
                or "You left your save, so you stopped hosting.", "info")
            return
        end
        if stopping then return end
        stopping = { t = 0.0, why = "You loaded another save, so the co-op session ended and your friend went home." }
        p1().say_bye()
    end)
    cfg = c
    require("mirror.hostrules").init(my_role)
    require("mirror.mysettings").init(my_role)
    require("mirror.modlist").init()
    require("mirror.itemclean").init(my_role)
    require("mirror.names").init(c)
    journal_tab.configure{
        model = model,
        act = {
            copy = function() copy_code((link.lobby() or {}).code) end,
            host = host, join = join, join_code = join_code, join_local = function() join(nil, nil) end,
            leave = leave, go_home = session.go_home_now, wait = session.wait_for_host,
            stop = stop_hosting,
            toggle_public = function()
                local l = link.lobby()
                local on = l and l.public and l.public ~= "off"
                if on then
                    link.bridge_cmd("public off")
                    notify.show("Your game is no longer listed.", "info")
                else
                    local name = ((l and l.name) or "Someone") .. "'s game"
                    link.bridge_cmd("public on " .. require("mirror.version").PROTOCOL .. " " .. name)
                    notify.show("Your game is listed in the server browser" .. (password ~= "" and " (with your password)" or "")
                        .. ". Anyone can ask to join - you still accept each one.", "good")
                end
            end,
            voice = function() require("mirror.voice").toggle() end,
            voice_vol = function() require("mirror.voice").cycle_volume() end,
            setting = function(key, tab)
                if tab == "mine" and key == "syncfx" then
                    -- the graphics mod: switched in mods.txt, runs from the next game start
                    local ml, ms = require("mirror.modlist"), require("mirror.mysettings")
                    local _, on = ml.state(ms.SYNCFX)
                    if not ml.set(ms.SYNCFX, not on) then
                        notify.show("Couldn't switch SyncFX (is a file in use or read-only?).", "bad"); return
                    end
                    -- ReShade (a dxgi.dll that loads with the game) goes and comes with it
                    local rs = ml.follow_reshade(not on)
                    local who = rs and "SyncFX and ReShade go " or "SyncFX goes "
                    notify.show(who .. (on and "off from your next game start." or "on from your next game start. Its own menu opens with F6.")
                        .. (rs == false and " ReShade couldn't be switched (see the log)." or ""), "info", nil, true)
                    if ml.restart_needed() then mods_restart_note() end
                elseif tab == "mine" and key == "gore" then
                    -- the gore mod: its Lua mod and asset pak, from the next game start
                    local ml, ms = require("mirror.modlist"), require("mirror.mysettings")
                    local _, on = ml.state(ms.GORE)
                    if not ml.set_gore(not on) then
                        notify.show("Couldn't switch the gore mod (is a file in use or read-only?).", "bad"); return
                    end
                    notify.show("Gore goes " .. (on and "off" or "on") .. " from your next game start.", "info", nil, true)
                    if ml.restart_needed() then mods_restart_note() end
                elseif tab == "mine" then require("mirror.mysettings").toggle(key)
                else require("mirror.hostrules").toggle(key) end
            end,
            refresh = function()
                if link.bridge_cmd("browse") then notify.show("Looking for public games...", "info") end
            end,
            set_password = set_password,
            chat_send = function(txt) return require("mirror.chat").send(txt) end,
            tp_accept = function() require("mirror.teleport").accept() end,
            tp_decline = function() require("mirror.teleport").decline() end,
            update = update,
            report = report,
            kick = kick,
            accept = function(id, name) answer("accept", id, name) end,
            allow = function(id, name) answer("allow", id, name) end,
            decline = function(id, name) answer("decline", id, name) end,
            cancel_join = cancel_join,
            clear_allowed = function()
                if link.bridge_cmd("clearallow") then notify.show("Nobody joins without asking any more.", "info") end
            end,
            mod_toggle = function(id)
                local ml = require("mirror.modlist")
                if not ml.toggle(id) then notify.show("Couldn't switch that mod (is a file in use or read-only?).", "bad"); return end
                if ml.restart_needed() then mods_restart_note() end
            end,
            mod_match = function()
                local peer = mods_peer()
                if not peer then return end
                local n, missing = require("mirror.modlist").match(peer)
                local msg = n > 0 and string.format("Switched %d mod%s like %s's.", n, n == 1 and "" or "s", peer.who) or ""
                if #missing > 0 then
                    msg = msg .. (msg ~= "" and " " or "") .. peer.who .. " also uses " .. table.concat(missing, ", ", 1, math.min(3, #missing))
                        .. (#missing > 3 and (" +" .. (#missing - 3)) or "") .. " - install " .. (#missing == 1 and "it" or "them") .. " to match."
                end
                if msg ~= "" then notify.show(msg, #missing > 0 and "bad" or "good", nil, true) end
                if require("mirror.modlist").restart_needed() then mods_restart_note() end
            end,
            -- the REALMS tab (realmplay.lua, realmmembers.lua)
            realm_list = function(force) require("mirror.realmplay").refresh_list(force) end,
            realm_open = function(id, how) require("mirror.realmplay").open(id, how) end,
            realm_invite = function(id) require("mirror.realmmembers").invite(id) end,
            realm_key = function(id) require("mirror.realmmembers").copy_key(id) end,
            -- the REALMS tab's SERVERS: the public server list and the owner's switch (realmmembers.lua)
            realm_browse = function(force) require("mirror.realmmembers").browse(force) end,
            realm_join_public = function(id, password, name) require("mirror.realmmembers").join_public(id, password, name) end,
            realm_set_public = function(id, on, password) require("mirror.realmmembers").set_public(id, on, password) end,
            realm_remove = function(id) require("mirror.realmplay").remove(id) end,
            realm_my_difficulty = function() require("mirror.realmplay").use_my_difficulty() end,
            realm_create = function(name) require("mirror.realmplay").create(name) end,
            realm_add = function(text)
                text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if text == "" then return false end
                local rm = require("mirror.realmmembers")
                if text:upper():sub(1, 6) == "SSRK1." then rm.use_key(text) else rm.redeem(text) end
                return true
            end,
            realm_friends = function() require("mirror.realmplay").add_members(nil) end,
            realm_end = function() require("mirror.realmplay").leave() end,
            realm_cancel = function() require("mirror.realmplay").cancel_create() end,
            -- the REALMS tab's BACKUPS: copies of my character in a Realm (backups.lua), apart from co-op's
            realm_backups = function(id) return require("mirror.backups").list_realm(id) end,
            realm_backup_now = function(id)
                local rm = require("mirror.realm")
                local f, why = require("mirror.backups").take_realm(id, rm.char_dir(id), "backed up by hand")
                if f then notify.show("Your character in this Realm is backed up.", "good")
                elseif why then notify.show("Couldn't back up your Realm character. Please check the SurrounSync log.", "bad")
                else notify.show("You have no character in this Realm yet - open it once first.", "info") end
            end,
            -- (a Realm character is only read when a Realm opens, so this applies at once: no restart like a co-op save's)
            realm_restore = function(id, folder, when)
                if not can_restore() then
                    notify.show("You can't restore while in co-op or a Realm. Leave first, or wait until your guest has left.", "bad")
                    return
                end
                local rm = require("mirror.realm")
                local ok, why = require("mirror.backups").restore_realm(id, folder, rm.char_dir(id), function(rid, files)
                    rm.hold_character(rid, nil)   -- (a held character would make the store a no-op)
                    return rm.store_character(rid, files)
                end)
                if ok then notify.show("Your character in this Realm is back to the backup from " .. (when or folder) .. ".", "good")
                else
                    log.error("menu: Realm character restore failed: " .. tostring(why))
                    notify.show("Couldn't restore your Realm character. Nothing was changed. Please check the SurrounSync log.", "bad")
                end
            end,
        },
        realms_on = function() return require("mirror.realm").enabled() end,
        realms = function() return require("mirror.realmplay").model() end,
        mods = function()
            local m = require("mirror.modlist").model(mods_peer())
            m.in_coop = my_role() ~= nil
            m.host_side = my_role() == "guest"
            return m
        end,
        backups = page,
        can_restore = can_restore,
    }
    quickchat.configure{
        active = function() return my_role() ~= nil end,
        send = function(txt) return require("mirror.chat").send(txt) end,
        recent = function(n) return require("mirror.chat").recent(n) end,
        tip = function(txt) return require("mirror.chatcmd").tip(txt) end,
        say = function(txt) notify.show(txt, "info") end,
    }
    game.keybind("H", { ModifierKey.CONTROL }, menu.key_host)
    for i, k in ipairs({ "One", "Two", "Three" }) do
        game.keybind(k, { ModifierKey.CONTROL }, function() menu.key_join(i) end)
    end
    game.on_tick(function(dt) util.safe(tick, "menu.tick", dt) end)
    game.on_ready(function()
        notify.show("SurrounSync is ready. Open the handbook (J) and choose CO-OP.", "info")
    end)
    log.info("menu: the co-op menu is the handbook's CO-OP tab (J)")
end

return menu
