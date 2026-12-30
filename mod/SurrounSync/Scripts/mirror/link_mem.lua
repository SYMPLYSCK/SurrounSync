-- The files this game and its bridge pass to each other, without opening files. One small file (mirror_mem.bin) that the
-- bridge keeps in memory is opened once; after that both sides only read and write inside it. Opening and closing ~100
-- files a second is what an antivirus program or a busy disk can hold up, and the game stood still that long (0.3 -
-- 19.5 s, player reports 2026-12, DBG-20261223-009).
--
-- Each "file" keeps its name: put/read/remove here instead of writing, reading and deleting it. While the bridge doesn't
-- answer in there (an older one, one that is starting, or link_memory = false) on() is false and the callers use the
-- real files as before; everything put meanwhile is handed over once it answers.
--
-- mirror_mem.bin (bridge/MemLink.cs has the other half; numbers are little-endian int64):
--   0    the bridge's header   magic, session, written, ack, read, beat, check
--   128  the game's header     the same
--   4096 the bridge's ring, then the game's ring, RING bytes each
-- "written" and "read" only grow; a byte's place is its position % RING. "ack" is the other side's session as last
-- seen: a side reads the other's ring only once its own session is acknowledged there, from position 0, so a restart on
-- either side starts both rings over. A record: u32 length of the rest, u8 flags, u16 name length, name, piece.

local log = require("mirror.log")

local mem = {}

local MAGIC, HEAD = 0x31304D454D535353, 56
local BRIDGE_AT, GAME_AT, DATA_AT, RING = 0, 128, 4096, 1048576
local FIRST, LAST, GONE, CMD = 1, 2, 4, 8
local PIECE = 65536        -- a longer text goes in pieces, so one never needs the whole ring free
local STALE_S = 10.0       -- no new beat for this long: the bridge hangs or is gone, back to the files
local LOOK_S = 1.0         -- while the file isn't there yet: how often it is looked for
local REOPEN_S = 15.0      -- open but silent this long: it may be a deleted file's handle, open what is there now
local PUMP_S = 0.002       -- once a frame
local BEAT_S = 0.5         -- my own beat, with nothing else to tell
local REFILE_S = 3.0       -- off this long: what the bridge only had from here goes into the real files

local dir, enabled
local rd, wr                       -- the open file: one handle to read with, one to write
local look_at, pump_at, opened_at = -100, -100, -100
local session, bridge = 0, 0       -- mine, and the bridge's I am connected to
local connected = false
local wpos, rpos, bridge_read = 0, 0, 0
local told_w, told_r, told_at = 0, 0, -100
local beat, seen_beat, beat_at = 0, nil, -100
local fails, retry_at = 0, -100
local box, vers, ver = {}, {}, 0   -- the bridge's files: name -> text, name -> a number that is new with each text
local parts = {}                   -- name -> pieces of a text still arriving
local mine = {}                    -- my files as last put (handed over again when the bridge starts anew)
local pend, order, first = {}, {}, 1   -- waiting for room: name -> text (false = removed), in the order first put
local cur, cur_at                  -- the text being sent in pieces, and how far it got
local cmds, cmd_n = {}, 0          -- commands the bridge hasn't taken yet: { key, text, at = where it ends in the ring }
local lost = {}                    -- commands a hanging bridge never took: link.lua sends them its other way
local refile, off_at = nil, -100
local stats = { on = 0, put = 0, got = 0, full = 0 }

local function check_of(a, b, c, d, e)
    local k = 0x2545F4914F6CDD1D
    k = (k ~ a) * 0x100000001B3; k = (k ~ b) * 0x100000001B3; k = (k ~ c) * 0x100000001B3
    k = (k ~ d) * 0x100000001B3; return (k ~ e) * 0x100000001B3
end

local function shut()
    if rd then pcall(rd.close, rd) end
    if wr then pcall(wr.close, wr) end
    rd, wr, seen_beat = nil, nil, nil
end

-- the bridge's header; nil when it was read half written (the next frame has it) or isn't one
local function read_head()
    if not rd:seek("set", BRIDGE_AT) then return nil end
    local s = rd:read(HEAD)
    if not s or #s < HEAD then return nil end
    local magic, ses, written, ack, read, bt, chk = string.unpack("<i8i8i8i8i8i8i8", s)
    if magic ~= MAGIC or chk ~= check_of(ses, written, ack, read, bt) then return nil end
    return ses, written, ack, read, bt
end

local function write_at(at, s)
    return wr:seek("set", at) and wr:write(s) and true or false
end

local function write_head(ses, written, ack, read)
    beat = beat + 1
    return write_at(GAME_AT, string.pack("<i8i8i8i8i8i8i8", MAGIC, ses, written, ack, read, beat,
        check_of(ses, written, ack, read, beat))) and wr:flush() and true or false
end

-- What the bridge hasn't read yet must not count any more before it is sent another way: one that hung and went on ran
-- five commands from in here and the same five again (test-link-mem.py hang). Then, how far it got after all.
local function void()
    if not (rd and wr and write_head(0, 0, 0, 0)) then return end
    local ses, _, _, read = read_head()
    if ses == bridge then bridge_read = read end
end

-- renewed: the bridge I talked to is gone for good (a new one starts over, as with the command file it clears)
local function drop(why, renewed)
    if connected then
        log.info("link_mem: off (" .. why .. ") - using files")
        -- (a bridge that is started again answers within seconds, and gets everything then)
        off_at, refile = os.clock() + (renewed and 20 or 0), {}
        for name in pairs(mine) do refile[#refile + 1] = name end
        if not renewed then
            void()
            for _, c in ipairs(cmds) do
                if not c.at or c.at > bridge_read then lost[#lost + 1] = c.text end
            end
        end
    end
    if not renewed then
        fails = fails + 1
        retry_at = os.clock() + math.min(60, 2 ^ math.min(fails, 6))
    end
    connected, bridge, session = false, 0, 0
    wpos, rpos, bridge_read = 0, 0, 0
    box, vers, parts, cmds = {}, {}, {}, {}
    pend, order, first, cur = {}, {}, 1, nil
end

local function broken(why) drop(why); shut() end

local function tell()
    local ok = write_head(session, wpos, bridge, rpos)
    told_w, told_r, told_at = wpos, rpos, os.clock()
    if not ok then broken("couldn't write") end
    return ok
end

local function queue(name, text)
    if pend[name] == nil then order[#order + 1] = name end
    pend[name] = text
    if cur == name then cur = nil end      -- (half sent: from the start again, the other side drops its pieces)
end

-- sends as many waiting records as there is room for; false: the link broke
local function flush()
    if not order[first] then return true end
    local out, n = {}, 0
    local room = RING - (wpos - bridge_read)
    while order[first] do
        local name = order[first]
        local text = pend[name]
        if cur ~= name then cur, cur_at = name, 0 end
        local flags, piece = 0, ""
        if text == false then flags = FIRST | LAST | GONE
        else
            piece = text:sub(cur_at + 1, cur_at + PIECE)
            flags = (cur_at == 0 and FIRST or 0) | (cur_at + #piece >= #text and LAST or 0)
            if name:sub(1, 1) == "\1" then flags = flags | CMD end
        end
        local rec = string.pack("<s4", string.pack("<Bs2", flags, name) .. piece)
        if n + #rec > room then stats.full = stats.full + 1; break end
        out[#out + 1], n = rec, n + #rec
        if flags & LAST ~= 0 then
            pend[name], order[first], cur = nil, nil, nil
            first = first + 1
            if flags & CMD ~= 0 then
                for _, c in ipairs(cmds) do if c.key == name then c.at = wpos + n end end
            end
        else cur_at = cur_at + #piece end
    end
    if not order[first] then order, first = {}, 1 end
    if n == 0 then return true end
    local s = table.concat(out)
    local at = wpos % RING
    local head = math.min(n, RING - at)
    local ok = write_at(DATA_AT + RING + at, s:sub(1, head))
    if ok and head < n then ok = write_at(DATA_AT + RING, s:sub(head + 1)) end
    -- (out of this program's buffer before the header that announces it)
    if not (ok and wr:flush()) then broken("couldn't write"); return false end
    wpos = wpos + n
    return true
end

local function take(written)
    local n = written - rpos
    if n == 0 then return true end
    if n < 0 or n > RING then return false end
    local at = rpos % RING
    local head = math.min(n, RING - at)
    local s = rd:seek("set", DATA_AT + at) and rd:read(head)
    if s and head < n then
        local more = rd:seek("set", DATA_AT) and rd:read(n - head)
        s = more and (s .. more)
    end
    if not s or #s ~= n then return false end
    local i = 1
    while i <= n do
        local ok, rec, nxt = pcall(string.unpack, "<s4", s, i)
        if not ok then return false end
        local ok2, flags, name, p = pcall(string.unpack, "<Bs2", rec)
        if not ok2 then return false end
        i = nxt
        ver = ver + 1
        if flags & GONE ~= 0 then box[name], parts[name], vers[name] = nil, nil, ver
        elseif flags & (FIRST | LAST) == FIRST | LAST then
            box[name], parts[name], vers[name] = rec:sub(p), nil, ver
        else
            if flags & FIRST ~= 0 then parts[name] = {} end
            local t = parts[name]
            if not t then return false end
            t[#t + 1] = rec:sub(p)
            if flags & LAST ~= 0 then box[name], parts[name], vers[name] = table.concat(t), nil, ver end
        end
        stats.got = stats.got + 1
    end
    rpos = written
    return true
end

local function open_file(now)
    if now - look_at < LOOK_S then return false end
    look_at = now
    -- (both opened for update and the reading one without a buffer: the C library answers a read at the same place
    -- of a read-only file from its buffer, and the header would never change)
    rd = io.open(dir .. "\\mirror_mem.bin", "r+b")
    wr = rd and io.open(dir .. "\\mirror_mem.bin", "r+b")
    if not wr then shut(); return false end
    rd:setvbuf("no")
    wr:setvbuf("full", 65536)
    opened_at, beat_at = now, now
    return true
end

-- off for good, it seems: what only the bridge's memory had goes into the real files, two a frame
local function to_files(now)
    if not refile or now - off_at < REFILE_S then return end
    for _ = 1, 2 do
        local name = table.remove(refile)
        if not name then refile = nil; return end
        local f = mine[name] and io.open(dir .. "\\" .. name, "wb")
        if f then f:write(mine[name]); f:close() end
    end
end

local function connect(ses)
    connected, bridge = true, ses
    wpos, rpos, bridge_read = 0, 0, 0
    refile = nil
    for name, text in pairs(mine) do queue(name, text) end
    stats.on = stats.on + 1
    log.info("link_mem: on - the bridge is reached through memory, no files")
    if flush() then tell() end
end

local function pump(now)
    if not connected then
        to_files(now)
        if now < retry_at then return end
    end
    if not rd and not open_file(now) then return end
    local ses, written, ack, read, bt = read_head()
    if ses and bt ~= seen_beat then
        -- (the first beat seen may be a dead bridge's last one: it has to move)
        local moved = seen_beat ~= nil
        seen_beat, beat_at = bt, now
        if not moved then return end
    elseif now - beat_at > STALE_S then
        if connected then drop("the bridge doesn't answer") end
        session = 0
        if now - opened_at > REOPEN_S and now - beat_at > REOPEN_S then shut() end
        return
    end
    if not ses then return end
    if connected and (ses ~= bridge or ack ~= session) then drop(ses == 0 and "the bridge stopped" or "the bridge started anew", true) end
    if ses == 0 then session = 0; return end
    if not connected then
        if session == 0 then
            session = math.random(1, 0x3FFFFFFFFFFFFFFF)
            tell()
        elseif ack == session then connect(ses) end
        return
    end
    bridge_read = read
    while cmds[1] and cmds[1].at and cmds[1].at <= read do table.remove(cmds, 1) end
    if not take(written) then broken("unreadable"); return end
    if not flush() then return end
    if wpos ~= told_w or rpos ~= told_r or now - told_at > BEAT_S then tell() end
    if fails > 0 and now - retry_at > 60 then fails = 0 end
end

function mem.tick()
    if not enabled then return end
    local now = os.clock()
    if now - pump_at < PUMP_S and now >= pump_at then return end
    pump_at = now
    pump(now)
end

-- folder: the one the bridge works in; on = false: never (link_memory = false, or a link without a bridge)
function mem.configure(folder, on)
    if folder == dir and on == enabled then return end
    drop("settings", true); shut()
    dir, enabled = folder, on
    look_at, retry_at, refile = -100, -100, nil
end

-- the bridge is about to be started again: nothing of the old one counts any more
function mem.forget() drop("the bridge is started again", true); shut(); look_at = os.clock() end

function mem.on() return connected end

-- a file of the bridge's: its text (nil: there is none) and a number that changes with every write of it
function mem.get(name)
    mem.tick()
    return box[name], vers[name]
end

-- a file of the bridge's by whichever way it comes; folder: where it is while it is a real one
function mem.read(name, folder)
    mem.tick()
    if connected then return box[name] end
    local f = io.open(folder .. "\\" .. name, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

-- Writes one of my files. true: the bridge gets it from here. false: write the real file too (kept here until then).
function mem.put(name, text)
    if not enabled then return false end
    mine[name] = text
    mem.tick()
    if not connected then return false end
    queue(name, text)
    stats.put = stats.put + 1
    if flush() and wpos ~= told_w then tell() end
    return connected
end

-- A session opens: what the last one put is not handed to a bridge that starts anew in this one (its goodbye told a
-- guest who had just joined that the host stopped). Voice settings are this PC's, put only when they change: they stay.
function mem.new_session()
    for name in pairs(mine) do if name ~= "mirror_voice.txt" then mine[name] = nil end end
end

function mem.remove(name)
    mine[name] = nil
    if connected then queue(name, false) end
end

-- a command for the bridge: they arrive in order and none replaces another. false: not connected
function mem.cmd(text)
    mem.tick()
    if not connected then return false end
    cmd_n = cmd_n + 1
    local key = "\1" .. cmd_n
    cmds[#cmds + 1] = { key = key, text = text }
    queue(key, text)
    if flush() and wpos ~= told_w then tell() end
    return true
end

-- the commands a bridge that stopped answering never took, once
function mem.lost_cmds()
    if #lost == 0 then return nil end
    local l = lost
    lost = {}
    return l
end

function mem.status()
    if not enabled then return "files" end
    return string.format("%s (on %d times, %d sent, %d got%s)", connected and "memory" or "files", stats.on, stats.put, stats.got,
        stats.full > 0 and (", full " .. stats.full .. " times") or "")
end

return mem
