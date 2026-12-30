-- Per-PC settings from mirror_settings.txt (transport, peer, test options).

local log = require("mirror.log")

local settings = {}

local FILE = "mirror_settings.txt"

local function onoff(v)
    v = v:lower()
    if v == "on" or v == "true" or v == "1" or v == "yes" then return true end
    if v == "off" or v == "false" or v == "0" or v == "no" then return false end
    return nil
end

local APPLY = {
    transport = function(cfg, v)
        v = v:lower()
        if v ~= "file" and v ~= "steam" then return false end
        cfg.transport = v
        return true
    end,
    peer = function(cfg, v)
        if v ~= "" and not v:match("^%d+$") then return false end
        cfg.steam = cfg.steam or {}
        cfg.steam.peer = v
        return true
    end,
    netsim = function(cfg, v)
        local b = onoff(v)
        if b == nil then return false end
        cfg.netsim.enabled = b
        return true
    end,
    linkdir = function(cfg, v)
        if not v:match("^[%w_]+$") then return false end
        cfg.link_dir = v
        return true
    end,
    testnet = function(cfg, v)
        local n = tonumber(v)
        if not n then return false end
        cfg.steam = cfg.steam or {}
        cfg.steam.test_port = math.floor(n)
        return true
    end,
    -- off: the bridge is reached through files, as before link_mem.lua (to compare, or if memory misbehaves on a PC)
    link_memory = function(cfg, v)
        local b = onoff(v)
        if b == nil then return false end
        cfg.link_memory = b
        return true
    end,
    devtest = function(cfg, v) cfg.devtest = (v == "on" or v == "true"); return true end,
    -- off: no backpack names at all (none of names.lua's inventory hooks are registered)
    backpack_names = function(cfg, v)
        local b = onoff(v)
        if b == nil then return false end
        cfg.backpack_names = b
        return true
    end,
    -- Realms (on by default: REALMS tab instead of MODS); off hides them
    realms = function(cfg, v)
        local b = onoff(v)
        if b == nil then return false end
        cfg.realms = cfg.realms or {}
        cfg.realms.enabled = b
        return true
    end,
    loglevel = function(cfg, v)
        v = v:upper()
        if not ({ ERROR = 1, WARN = 1, INFO = 1, DEBUG = 1 })[v] then return false end
        cfg.debug.log_level = v
        return true
    end,
    saved = function(cfg, v)
        if not v:match("^[%w_]+$") then return false end
        cfg.phase2.saved_override = v
        return true
    end,
    latency_ms = function(cfg, v) cfg.netsim.latency_ms = tonumber(v); return cfg.netsim.latency_ms ~= nil end,
    jitter_ms = function(cfg, v) cfg.netsim.jitter_ms = tonumber(v); return cfg.netsim.jitter_ms ~= nil end,
    loss = function(cfg, v) cfg.netsim.loss = tonumber(v); return cfg.netsim.loss ~= nil end,
    -- help messages: en, ru, de, es, fr, pt or auto (the Windows display language)
    language = function(cfg, v) return require("mirror.i18n").set(v) end,
}

function settings.apply(cfg)
    local f = io.open(FILE, "r")
    if not f then return "config.lua" end
    local n, first = 0, true
    local keys = {}
    for k in pairs(APPLY) do keys[#keys + 1] = k end
    table.sort(keys)
    for line in f:lines() do
        -- (Notepad's "UTF-8" puts a BOM before the first line: that key never matched)
        if first then line = line:gsub("^\239\187\191", ""); first = false end
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and not line:match("^[#;]") then
            local k, v = line:match("^([%w_]+)%s*=%s*(.-)$")
            local fn = k and APPLY[k:lower()]
            v = v and v:gsub('^"(.*)"$', "%1")
            local ok, good = false, false
            if fn then ok, good = pcall(fn, cfg, v) end
            if not fn then
                log.warn(FILE .. ": unknown line '" .. line .. "' (keys: " .. table.concat(keys, ", ") .. ")")
            elseif not (ok and good) then
                log.warn(FILE .. ": bad value in '" .. line .. "' - ignored")
            else
                n = n + 1
            end
        end
    end
    f:close()
    return n > 0 and FILE or "config.lua"
end

return settings
