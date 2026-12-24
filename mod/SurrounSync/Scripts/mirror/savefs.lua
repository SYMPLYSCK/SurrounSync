-- Safe file writes for saves: write a temp file, swap it in, and repair after a crash.

local uepath = require("mirror.uepath")

local savefs = {}

local NEW, OLD = ".mirror-new", ".mirror-old"

local BFU = "/Script/BlueprintFileUtils.Default__BlueprintFileUtilsBPLibrary"
local function bfu() return require("mirror.util").cdo(BFU) end

-- Lua's io/os take a path in the Windows ANSI code page, and a save's name comes from the game as UTF-8: a save named
-- with a letter outside ASCII ("città2") was found by nothing here - no backup, so nobody could join that host
-- (report 2026-12-08). A path with such a byte past the %LOCALAPPDATA% prefix (that prefix is io's own spelling) goes
-- through the engine's own file functions (UTF-8, any code page) only, its bytes through an ASCII scratch file; every
-- other path is opened as before. Never io first: io.open(.., "wb") on a UTF-8 name in an ASCII folder doesn't fail,
-- it makes a garbled name - a sidecar's write then moved the real file aside and deleted it (Sentinel R3).
local files = {
    exists = function(p) local ok, r = pcall(function() return bfu():FileExists(p) end); return ok and r == true end,
    copy = function(dst, src) local ok, r = pcall(function() return bfu():CopyFile(dst, src, true, false) end); return ok and r == true end,
    move = function(dst, src) local ok, r = pcall(function() return bfu():MoveFile(dst, src, true, false) end); return ok and r == true end,
    delete = function(p) local ok, r = pcall(function() return bfu():DeleteFile(p, false, false) end); return ok and r == true end,
    dir_exists = function(p) local ok, r = pcall(function() return bfu():DirectoryExists(p) end); return ok and r == true end,
}
function savefs.set_file_backend(b) if b then files = b end end

-- true: the path has bytes from the game (UTF-8) that io/os would misread. (A segment that isn't UTF-8 is io's own
-- ANSI spelling - a non-ASCII user name from os.getenv - and opens as it always did; one mixing both goes to the
-- engine, where the ANSI part fails safely instead of io writing a garbled name.)
local function is_utf8(s)
    local i, n = 1, #s
    while i <= n do
        local c = s:byte(i)
        local k = c < 0x80 and 0 or (c >= 0xC2 and c <= 0xDF) and 1 or (c >= 0xE0 and c <= 0xEF) and 2
            or (c >= 0xF0 and c <= 0xF4) and 3 or nil
        if not k or i + k > n then return false end
        for j = i + 1, i + k do
            local b = s:byte(j)
            if b < 0x80 or b > 0xBF then return false end
        end
        i = i + k + 1
    end
    return true
end
local function wide(p)
    if uepath.ascii(p) then return false end
    local a = os.getenv("LOCALAPPDATA")
    a = a and a:gsub("[\\/]+$", "")
    if a and p:sub(1, #a):lower() == a:lower() then p = p:sub(#a + 1) end
    for seg in p:gmatch("[^\\/]+") do
        if not uepath.ascii(seg) and is_utf8(seg) then return true end
    end
    return false
end
-- (one name per game: two games on one PC share TEMP)
local scratch_id, scratch_n = string.format("%x%x", os.time(), math.random(0, 0x7fffffff)), 0
local function scratch()
    scratch_n = scratch_n + 1
    return (os.getenv("TEMP") or os.getenv("TMP") or ".") .. "\\SurrounSync_io_" .. scratch_id .. "_" .. scratch_n .. ".tmp"
end

local function get(path)
    if wide(path) then
        if not files.exists(uepath.of(path)) then return nil, "No such file: " .. path, true end
        local tmp = scratch()
        local s
        if files.copy(uepath.of(tmp), uepath.of(path)) then
            local t = io.open(tmp, "rb")
            s = t and t:read("a")
            if t then t:close() end
        end
        os.remove(tmp)
        if s then return s end
        return nil, "can't read " .. path .. " through the engine", false
    end
    local f, err = io.open(path, "rb")
    if not f then return nil, tostring(err), tostring(err):find("No such file", 1, true) ~= nil end
    local s = f:read("a")
    f:close()
    return s
end

local function put(path, data)
    if wide(path) then
        local tmp = scratch()
        local t, err = io.open(tmp, "wb")
        if not t then return false, err end
        t:write(data)
        t:close()
        if files.move(uepath.of(path), uepath.of(tmp)) then return true end
        os.remove(tmp)
        return false, "can't write " .. path .. " through the engine"
    end
    local f, err = io.open(path, "wb")
    if not f then return false, err end
    f:write(data)
    f:close()
    return true
end

local function has(path)
    if wide(path) then return files.exists(uepath.of(path)) end
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

local function rm(path)
    if wide(path) then return files.exists(uepath.of(path)) and files.delete(uepath.of(path)) end
    return os.remove(path) == true
end

-- (like os.rename: never over a file that is there)
local function mv(from, to)
    if not (wide(from) or wide(to)) then return os.rename(from, to) end
    if has(to) then return nil, to .. " is there already" end
    if not has(from) then return nil, "No such file: " .. from end
    if files.move(uepath.of(to), uepath.of(from)) then return true end
    return nil, "can't move " .. from .. " through the engine"
end

function savefs.read(path)
    return (get(path))
end

function savefs.read_file(path)
    return get(path)
end

function savefs.exists(path) return has(path) == true end

function savefs.remove(path) return rm(path) == true end

-- A set (write_set) goes in whole or not at all, also across folders (a slot's files and its sidecar beside the
-- slots): one by one, a crash between two swaps left some files new and the rest old, and the per-file repair kept
-- that mix (audit 2026-10-30). JOURNAL in the first file's folder is the commit point: put in place once every new
-- copy is written and checked, removed after the swaps. Each other folder of the set gets a pointer (the same text)
-- before the commit, so the repair of any file of the set finds it: a set whose journal is there is finished, any
-- other is undone file by file.
local JOURNAL = "mirror-saveset.txt"

local function dir_of(path) return path:match("^(.*)[\\/][^\\/]*$") or "." end
local function same_place(a, b) return a:lower():gsub("/", "\\") == b:lower():gsub("/", "\\") end

local function journal_text(primary, set)
    local out = { "set " .. primary }
    for _, f in ipairs(set) do out[#out + 1] = "file " .. f.path end
    out[#out + 1] = "END"
    return table.concat(out, "\n") .. "\n"
end

-- false: this folder is in a committed set that couldn't be finished now (tried again at the next repair)
local function recover(dir)
    local here = dir .. "\\" .. JOURNAL
    rm(here .. NEW)
    local s = savefs.read(here)
    if not s then return true end
    local primary = s:match("^set ([^\n]+)\n")
    local committed = primary ~= nil and s:sub(-5) == "\nEND\n" and savefs.read(primary) == s
    if not committed then rm(here); return true end
    local set, dirs = {}, {}
    for p in s:gmatch("\nfile ([^\n]+)") do set[#set + 1] = p end
    for _, p in ipairs(set) do
        if savefs.exists(p .. NEW) then
            if savefs.exists(p) then
                if savefs.exists(p .. OLD) then rm(p .. OLD) end
                if not mv(p, p .. OLD) then return false end
            end
            if not mv(p .. NEW, p) then return false end
        end
    end
    for _, p in ipairs(set) do
        rm(p .. OLD)
        local d = dir_of(p) .. "\\" .. JOURNAL
        if not same_place(d, primary) then dirs[d] = true end
    end
    -- pointers first, the journal last: a crash in between leaves the journal, which then finds nothing more to do
    for d in pairs(dirs) do rm(d) end
    rm(primary)
    return true
end

function savefs.repair(path)
    if not recover(dir_of(path)) then return end
    if savefs.exists(path .. OLD) then
        if savefs.exists(path) then rm(path .. OLD) else mv(path .. OLD, path) end
    end
    if savefs.exists(path .. NEW) then rm(path .. NEW) end
end

function savefs.write(path, data)
    savefs.repair(path)
    local new, old = path .. NEW, path .. OLD
    local wrote, err = put(new, data)
    if not wrote then return false, "can't write " .. new .. ": " .. tostring(err) end
    if savefs.read(new) ~= data then
        rm(new)
        return false, "the written copy differs (disk full?): " .. new
    end
    local had = savefs.exists(path)
    if had then
        local ok, e = mv(path, old)
        if not ok then rm(new); return false, "can't move " .. path .. " aside: " .. tostring(e) end
    end
    local ok, e = mv(new, path)
    if not ok then
        if had then mv(old, path) end
        rm(new)
        return false, "can't put " .. path .. " in place: " .. tostring(e)
    end
    if had then rm(old) end
    return true
end

function savefs.write_set(set)
    if #set == 0 then return true end
    -- (an earlier set that couldn't be finished yet owns the new copies in its folders: none of them are touched)
    for _, f in ipairs(set) do
        if not recover(dir_of(f.path)) then return false, "an earlier save in " .. dir_of(f.path) .. " isn't finished yet" end
    end
    for _, f in ipairs(set) do savefs.repair(f.path) end
    local primary = dir_of(set[1].path) .. "\\" .. JOURNAL
    local text = journal_text(primary, set)
    local pointers = {}
    local function unstage(from)
        for k = from, #set do rm(set[k].path .. NEW) end
        for _, p in ipairs(pointers) do rm(p) end
    end
    for _, f in ipairs(set) do
        local wrote, err = put(f.path .. NEW, f.data)
        if not wrote then unstage(1); return false, "can't write " .. f.path .. NEW .. ": " .. tostring(err) end
        if savefs.read(f.path .. NEW) ~= f.data then unstage(1); return false, "the written copy differs (disk full?): " .. f.path end
    end
    for _, f in ipairs(set) do
        local p = dir_of(f.path) .. "\\" .. JOURNAL
        local known = same_place(p, primary)
        for _, q in ipairs(pointers) do known = known or same_place(p, q) end
        if not known then
            pointers[#pointers + 1] = p
            put(p, text)
            if savefs.read(p) ~= text then unstage(1); return false, "can't write " .. p end
        end
    end
    -- the commit point
    put(primary .. NEW, text)
    if savefs.read(primary .. NEW) ~= text or not mv(primary .. NEW, primary) then
        rm(primary .. NEW)
        unstage(1)
        return false, "can't write " .. primary
    end
    local done = {}
    for i, f in ipairs(set) do
        local had = savefs.exists(f.path)
        local ok, e = true, nil
        if had then ok, e = mv(f.path, f.path .. OLD) end
        if ok then
            ok, e = mv(f.path .. NEW, f.path)
            if not ok and had then mv(f.path .. OLD, f.path) end
        end
        if not ok then
            -- undone here, so no longer committed (if even that fails, the next repair finishes the set)
            if not rm(primary) then return false, "can't put " .. f.path .. " in place: " .. tostring(e) end
            for j = #done, 1, -1 do
                local d = done[j]
                if d.had then mv(d.path, d.path .. NEW); mv(d.path .. OLD, d.path); rm(d.path .. NEW)
                else rm(d.path) end
            end
            unstage(i)
            return false, "can't put " .. f.path .. " in place: " .. tostring(e)
        end
        done[#done + 1] = { path = f.path, had = had }
    end
    for _, d in ipairs(done) do if d.had then rm(d.path .. OLD) end end
    for _, p in ipairs(pointers) do rm(p) end
    rm(primary)
    return true
end

function savefs.copy(src, dst)
    local data = savefs.read(src)
    if not data then return false, "can't read " .. src end
    return savefs.write(dst, data)
end

local function str(v)
    if type(v) == "string" then return v end
    local s
    pcall(function() s = v:ToString() end)
    if type(s) ~= "string" then pcall(function() s = v:get():ToString() end) end
    return s
end

local backend = {
    mkdir = function(p)
        local ok, r = pcall(function() return bfu():MakeDirectory(p, true) end)
        return ok and r == true
    end,
    list_dirs = function(p)
        local out = {}
        local ok = pcall(function() bfu():FindRecursive(p, out, "*", false, true) end)
        if not ok then return nil end
        local arr = out.FoundPaths or out
        local names, prefix = {}, (p:gsub("[\\/]+$", "") .. "\\"):lower():gsub("/", "\\")
        local function add(v)
            local full = (str(v) or ""):gsub("/", "\\")
            local rest = full:lower():sub(1, #prefix) == prefix and full:sub(#prefix + 1) or nil
            if rest and rest ~= "" and not rest:find("\\", 1, true) then names[#names + 1] = rest end
        end
        if type(arr) == "table" then for _, v in ipairs(arr) do add(v) end
        else pcall(function() arr:ForEach(function(_, e) add(e:get()) end) end) end
        return names
    end,
    rmdir = function(p)
        local ok, r = pcall(function() return bfu():DeleteDirectory(p, false, true) end)
        return ok and r == true
    end,
    rmdir_empty = function(p)
        local ok, r = pcall(function() return bfu():DeleteDirectory(p, false, false) end)
        return ok and r == true
    end,
}

function savefs.set_dir_backend(b) if b then backend = b end end
function savefs.mkdir(path)
    if backend.mkdir(uepath.of(path)) == true then return true end
    if uepath.ascii(path) then return false end
    -- last resort: cmd's mkdir reads the path in the ANSI code page, like io.open
    os.execute('mkdir "' .. path:gsub('"', "") .. '" >nul 2>nul')
    return savefs.dir_exists(path)
end
function savefs.list_dirs(path) return backend.list_dirs(uepath.of(path)) end
function savefs.rmdir(path) return backend.rmdir(uepath.of(path)) == true end
-- only an empty folder (anything still in it keeps it)
function savefs.rmdir_empty(path) return backend.rmdir_empty(uepath.of(path)) == true end

function savefs.dir_exists(dir)
    if wide(dir) then return files.dir_exists(uepath.of(dir)) end
    local probe = dir .. "\\.mirror_probe"
    local f = io.open(probe, "wb")
    if not f then return false end
    f:close()
    os.remove(probe)
    return true
end

local CRC = {}
for i = 0, 255 do
    local c = i
    for _ = 1, 8 do c = (c & 1) == 1 and (0xEDB88320 ~ (c >> 1)) or (c >> 1) end
    CRC[i] = c
end

function savefs.crc32(s)
    local c, byte = 0xFFFFFFFF, string.byte
    for i = 1, #s, 64 do
        local b = { byte(s, i, i + 63) }
        for k = 1, #b do c = CRC[(c ~ b[k]) & 0xFF] ~ (c >> 8) end
    end
    return string.format("%08x", c ~ 0xFFFFFFFF)
end

return savefs
