-- Detects the same install running twice (two games sharing one folder).

local log = require("mirror.log")

local instance = {}

local FILE = "mirror_instance.txt"
local nonce = string.format("%d%06d", os.time(), math.random(0, 999999))
local beat_in = 0.0
local other_seen = -math.huge
local warned = false
-- Opened once and read and written in place (a line is always as long as the one before). Written anew every 2 s - a new
-- file, a delete and a rename on the game's own thread - it was something for an antivirus to scan each time, with the
-- game standing still meanwhile (DBG-20261223-009).
local file, retry_at = nil, -math.huge

function instance.duplicate() return os.time() - other_seen <= 8 end

local function open_file()
    if file then return true end
    if os.time() < retry_at then return false end
    file = io.open(FILE, "r+b") or io.open(FILE, "w+b")
    if not file then retry_at = os.time() + 30; return false end
    file:setvbuf("no")      -- (else a read at the same place is answered from the C library's buffer)
    return true
end

function instance.tick(dt, on_found)
    beat_in = beat_in - dt
    if beat_in > 0 then return end
    beat_in = 2.0
    if not open_file() then return end
    local s = file:seek("set", 0) and file:read(64)
    local n, t = (s or ""):match("^(%d+) (%d+)")
    if n and n ~= nonce and os.time() - (tonumber(t) or 0) <= 6 then
        other_seen = os.time()
        if not warned then
            warned = true
            log.warn("instance: this game install is running TWICE (same folder, same saves) - co-op joining is "
                .. "blocked in this setup; use the separate guest install for one-PC tests")
            if on_found then on_found() end
        end
    end
    if not (file:seek("set", 0) and file:write(nonce .. " " .. os.time() .. "\n")) then
        pcall(file.close, file)
        file, retry_at = nil, os.time() + 30
    end
end

return instance
