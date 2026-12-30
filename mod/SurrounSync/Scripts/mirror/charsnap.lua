-- Copies of the character being played in a co-op save - a co-op guest's, a Realm player's - kept in Backups while
-- the session runs (backups.take_live). The co-op save is emptied when the session ends, and a leave that went wrong
-- lost that character with nothing to bring it back from (report 2026-12-14). One every few minutes at most, only
-- between saves and loads (two checks in a row with neither), never a twin of the newest one. Leaving takes one more:
-- slotguard.copy_character_home, session's character_home, realmplay's last upload.

local log = require("mirror.log")
local backups = require("mirror.backups")
local slotguard = require("mirror.slotguard")

local charsnap = {}

local CHECK_S = 2.0
local every, check_in, clock, last_at, calm = 300.0, 0.0, 0.0, -math.huge, false

-- save.live_backup_minutes: 0 / false = no copies while playing (leaving still takes one)
function charsnap.configure(c)
    local m = c and c.save and c.save.live_backup_minutes
    if m == nil then m = 5 end
    every = (type(m) == "number" and m > 0) and m * 60.0 or nil
end

local function take()
    local session = require("mirror.session")
    if session.saving() or session.loading() then calm = false; return end
    if not calm then calm = true; return end
    calm = false
    -- (a host's or solo player's own save: no session file to open for it every 4 s)
    if not slotguard.is_coop(session.current_name()) then return end
    local t = slotguard.log_read()
    if not (t and t.step == "joined" and t.coop and session.current_name() == t.coop) then return end
    if not (t.realm or slotguard.is_own(t.own)) or not slotguard.has_character(t.coop) then return end
    last_at = clock
    local f, why = backups.take_live(t, t.realm and "while playing" or "co-op character, playing")
    if not f then log.warn("charsnap: the character in " .. t.coop .. " isn't backed up: " .. tostring(why)) end
end

function charsnap.tick(dt)
    clock = clock + (dt or 0)
    check_in = check_in - (dt or 0)
    if check_in > 0 or not every or clock < last_at + every or not backups.root() then return end
    check_in = CHECK_S
    take()
end

return charsnap
