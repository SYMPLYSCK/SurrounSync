-- What has become of a place: the same for every player, and for whoever joins later.
--
-- Decompiled 2026-12-29 (game build 27708476); nothing of this was passed on before:
--   trash     a pile of trash broken up (TrashObject.IsDestroyed; saved)
--   turret    a bandit turret whose gun was taken off (its component's Dead): it stood armed for everyone else, who
--             could each take the gun as well
--   area      an area's own crate was opened (BP_POIManager.UniqueContainerLooted?, saved: opened by a guest it was
--             there again at the host's next load), and how many of its bosses are dead (its map marker)
--   keypad    the code of a keypad door and of the note that tells it: each game rolled its own, so a code read out
--             by one player was wrong for the others
--   well      the water left in a well (BP_WaterWell.CurrentWater, saved)
--
-- The host's world is the truth: it sends the state of every place that isn't as the map has it. A guest's own change
-- goes to the host, which makes it in its world, and so it reaches everyone. (Quietly: the scrap, the XP and the gun
-- go to the player who did it, in their own game.)

local log = require("mirror.log")
local util = require("mirror.util")
local link = require("mirror.link")
local events = require("mirror.events")
local game = require("mirror.game")
local peers = require("mirror.peers")

local places = {}

local STEP = 0.2             -- s between two kinds: each is read once a second
local READ_EVERY = 0.9
local GUEST_SETTLE = 5.0     -- s after arriving: the save's own states come in
local WATER_EVERY = 5.0      -- s between two lists of the wells (they fill all the time)
local WATER_OFF = 10.0       -- a well this far from the host's is set (both fill by themselves: a little is timing)
local WATER_HOLD = 10.0      -- s after a drink here before the host's number counts again (it hears of it first)
local WATER_MAX = 2000
local MAX_TRIES = 5          -- times one place is set to the same state before it is left alone
local WAIT_S = 20.0          -- s a guest's change waits on the host for its place to be found

local role, session
local peer_live = function() return true end

local function class(p) return p .. "." .. p:match("([^/]+)$") .. "_C" end
-- read(o): its state as text, nil while it is as the map has it. set(o, v): make it the other game's. mine(v): is this
-- state one a guest's player brought about (told to the host when it turns so)
local function flag(v) return v == "1" end
local KINDS = {
    { id = "trash", path = class("/Game/Blueprints/Other/InteractableWorldObject/TrashObject"), mine = flag,
      read = function(o) return o.IsDestroyed == true and "1" or nil end,
      set = function(o)
          o.IsDestroyed = true
          o:SetActorHiddenInGame(true)
          o:SetActorEnableCollision(false)
      end },
    { id = "turret", path = class("/Game/AI/BP_BanditTurret_AI"), hooked = true, mine = flag,
      read = function(o) return o.BP_TurretAIComponent.Dead == true and "1" or nil end,
      set = function(o)
          o.BP_TurretAIComponent.Dead = true
          o.BP_TurretAIComponent["Can Attack"] = false
          o.Turret:SetVisibility(false, false)
      end },
    { id = "area", path = class("/Game/POI/BP_POIManager"), hooked = true,
      mine = function(v) return v ~= nil and v:sub(1, 2) == "1/" end,
      read = function(o)
          local open, dead = o["UniqueContainerLooted?"] == true, tonumber(o.BossesDefeated) or 0
          return (open or dead > 0) and string.format("%d/%d", open and 1 or 0, dead) or nil
      end,
      set = function(o, v)
          local open, dead = v:match("^(%d)/(%d+)$")
          if open == "1" then o["UniqueContainerLooted?"] = true end
          -- (bosses live and die on the host only; its BossDeath counts one more and writes the marker's text)
          if role ~= "guest" then return end
          dead = tonumber(dead) or 0
          local have = tonumber(o.BossesDefeated) or 0
          if have > dead then o.BossesDefeated = dead end
          for _ = 1, math.min(dead - have, 10) do o:BossDeath() end
      end },
    -- (asked for as doors.lua asks: one list, walked with the other doors)
    { id = "keypad", path = class("/Game/Blueprints/Other/Doors/Keypad/BP_KeypadDoor"), group = "BP_MasterDoor_C",
      read = function(o) local c = tonumber(o.Code) or 0; return c > 0 and string.format("%d", c) or nil end,
      set = function(o, v)
          o.Code = tonumber(v)
          local note = o.NoteRef
          if util.valid(note) then note.Code = tonumber(v) end
      end },
    { id = "well", path = class("/Game/Blueprints/Other/Objects/BP_WaterWell"), hooked = true, water = true,
      read = function(o) return tonumber(o.CurrentWater) end },
}
local BY_ID = {}
for _, k in ipairs(KINDS) do
    k.cls = k.path:match("%.([^%.]+)$")
    k.hooks = k.hooked and k.path or nil
    BY_ID[k.id] = k
end

local channel = events.reliable("places")
local BLOBS = { "place_state", "wells" }
local step_in, step_i, here_for, now = 0.0, 0, 0.0, 0.0
local want = {}              -- guest: kind -> { place -> state } of the host
local base = {}              -- guest: kind .. place -> state last seen here ("" = as the map has it)
local tries = {}             -- guest: kind .. place -> { v, n }
local water, hold = {}, {}   -- guest: place -> water last seen here; no setting it before
local waiting = {}           -- host: { k, id, v, till } of a guest, its place not found yet
local sent, sent_water, water_at = nil, nil, -100
local stats = { told = 0, set = 0, taken = 0 }
-- (a host of 6 has five copies of this module: one reads the world, all send what it read)
local read = peers.shared("places")

local function read_state(k, o)
    local ok, v = pcall(k.read, o)
    if ok then return v end
    return nil
end

-- The number itself, not the game's Event_UpdateWater: that one starts with DelayUntilNextTick, so the drop came a frame
-- later and a guest took the host's number for a drink of its own - told back, taken off again, every 10 s until the well
-- was empty (kit 2026-12-29). Every well writes its number anew each 5 s anyway: an open look at it follows.
local function set_water(o, v)
    o.CurrentWater = math.max(0, math.min(WATER_MAX, v))
end

-- (asked every time, 6 us, not kept by address: rolled.lua's fact says why)
local function place_of(o)
    local l
    pcall(function() l = o:K2_GetActorLocation() end)
    -- (at the world's origin: destroyed, part of a camp that isn't in its place yet, or a template)
    if not l or (math.abs(l.X) < 100 and math.abs(l.Y) < 100 and math.abs(l.Z) < 100) then return nil end
    return string.format("%d,%d,%d", math.floor(l.X / 10 + 0.5), math.floor(l.Y / 10 + 0.5), math.floor(l.Z / 10 + 0.5))
end

-- place -> actor of one kind; nil while its class isn't walked yet
local function here(k)
    local list, walked = util.instances(k.cls, k.hooks, k.group)
    if not walked then return nil end
    local out = {}
    for _, o in ipairs(list) do
        local id = util.valid(o) and place_of(o)
        if id then out[id] = o end
    end
    return out
end

-- (a camp's parts stand where the host's do to 1 mm: the rounded place can be one off)
local function find(objs, id)
    if objs[id] then return objs[id], id end
    local x, y, z = id:match("^(%-?%d+),(%-?%d+),(%-?%d+)$")
    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    if not z then return nil end
    for i, o in pairs(objs) do
        local a, b, c = i:match("^(%-?%d+),(%-?%d+),(%-?%d+)$")
        if math.abs(a - x) <= 1 and math.abs(b - y) <= 1 and math.abs(c - z) <= 1 then return o, i end
    end
    return nil
end

-- host ----------------------------------------------------------------------------------------------------------------

local function read_kind(k)
    local c = os.clock()
    read.at, read.text = read.at or {}, read.text or {}
    if read.at[k.id] and c - read.at[k.id] < READ_EVERY then return end
    local objs = here(k)
    if not objs then return end
    local lines = {}
    for id, o in pairs(objs) do
        local v = read_state(k, o)
        if v and k.water then v = string.format("%d", math.floor(v / 5 + 0.5) * 5) end
        if v then lines[#lines + 1] = k.id .. " " .. id .. " " .. v end
    end
    table.sort(lines)
    read.at[k.id], read.text[k.id] = c, "=" .. k.id .. (lines[1] and "\n" or "") .. table.concat(lines, "\n")
end

local function send()
    local out = {}
    for _, k in ipairs(KINDS) do
        if not k.water and read.text and read.text[k.id] then out[#out + 1] = read.text[k.id] end
    end
    local body = table.concat(out, "\n")
    -- (not "places", the channel's name: the other game's pump would read the list and drop it)
    if body ~= "" and body ~= sent then sent = body; link.put_blob("place_state", body) end
    local w = read.text and read.text.well
    if w and w ~= sent_water and now - water_at >= WATER_EVERY then
        sent_water, water_at = w, now
        link.put_blob("wells", w)
    end
end

-- a guest's change, made in this world; false: its place isn't here (yet)
local function take(k, id, v)
    local objs = here(k)
    local o = objs and find(objs, id)
    if not o then return false end
    local ok, err
    if k.water then
        ok, err = pcall(set_water, o, (read_state(k, o) or 0) - (tonumber(v) or 0))
    elseif k.mine(read_state(k, o)) then return true
    else ok, err = pcall(k.set, o, v) end
    if read.at then read.at[k.id] = nil end
    stats.taken = stats.taken + 1
    if not k.water then
        log.info("places: " .. k.id .. " at " .. id .. " changed by the other player - here too" .. (ok and "" or (" FAILED: " .. tostring(err))))
    end
    return true
end

local function on_message(p)
    if role ~= "host" then return end
    local kind, id, v = p:match("^(%a+) (%-?%d+,%-?%d+,%-?%d+) (%S+)$")
    local k = kind and BY_ID[kind]
    if not k then return end
    if k.water then
        local n = tonumber(v)
        if not n or not (n > 0 and n <= WATER_MAX) then return end
    elseif not (k.mine and k.mine(v)) then return end
    if not take(k, id, v) and #waiting < 200 then waiting[#waiting + 1] = { k = k, id = id, v = v, till = now + WAIT_S } end
end

-- guest ---------------------------------------------------------------------------------------------------------------

local function parse(body)
    for line in body:gmatch("[^\n]+") do
        local h = line:match("^=(%a+)$")
        if h then want[h] = {}
        else
            local kind, id, v = line:match("^(%a+) (%S+) (%S+)$")
            if kind and want[kind] then want[kind][id] = v end
        end
    end
end

local function tell(k, id, v)
    stats.told = stats.told + 1
    channel:send(k.id .. " " .. id .. " " .. v)
end

local function guest_water(k, objs)
    for id, o in pairs(objs) do
        local cur = read_state(k, o)
        if cur then
            local last = water[id]
            if last and cur < last - 0.5 then
                tell(k, id, string.format("%.1f", last - cur))
                hold[id] = now + WATER_HOLD
            end
            water[id] = cur
        end
    end
    for wid, v in pairs(want.well or {}) do
        local o, id = find(objs, wid)
        local cur = o and water[id]
        local d = cur and (tonumber(v) or cur) - cur
        if d and math.abs(d) > WATER_OFF and now >= (hold[id] or 0) then
            pcall(set_water, o, cur + d)
            water[id] = read_state(k, o) or water[id]
        end
    end
end

local function guest_kind(k)
    -- (nothing is told before the host's list came: what differs then is no change of mine)
    if not want[k.id] then return end
    local objs = here(k)
    if not objs then return end
    if k.water then guest_water(k, objs); return end
    for id, o in pairs(objs) do
        local key = k.id .. id
        local v = read_state(k, o) or ""
        local was = base[key]
        base[key] = v
        if was and was ~= v and k.mine and k.mine(v) and not k.mine(was) then
            tell(k, id, v)
            log.info("places: " .. k.id .. " at " .. id .. " changed here - telling the host")
        end
    end
    for wid, v in pairs(want[k.id]) do
        local o, id = find(objs, wid)
        local key = o and (k.id .. id)
        if o and base[key] ~= v then
            local t = tries[key]
            if not t or t.v ~= v then t = { v = v, n = 0 }; tries[key] = t end
            if t.n < MAX_TRIES then
                t.n = t.n + 1
                local ok, err = pcall(k.set, o, v)
                base[key] = read_state(k, o) or ""
                stats.set = stats.set + 1
                if not ok then log.every("places.set." .. k.id, 30, "places: " .. k.id .. " at " .. id .. " FAILED: " .. tostring(err)) end
            end
        end
    end
end

function places.tick(dt)
    now = now + dt
    channel:pump(function(p) util.safe(on_message, "places.message", p) end)
    if role == "guest" then
        if not session.in_world() then
            here_for, base, tries, water, hold = 0.0, {}, {}, {}, {}
            return
        end
        for _, name in ipairs(BLOBS) do
            local b = peer_live() and link.get_blob(name) or nil
            if b then parse(b) end
        end
    elseif role ~= "host" then return end
    here_for = here_for + dt
    step_in = step_in - dt
    if step_in > 0 then return end
    step_in = STEP
    step_i = step_i % #KINDS + 1
    local k = KINDS[step_i]
    if role == "guest" then
        if here_for >= GUEST_SETTLE then util.safe(guest_kind, "places.guest", k) end
        return
    end
    if not util.valid(game.player()) then return end
    for i = #waiting, 1, -1 do
        local w = waiting[i]
        if take(w.k, w.id, w.v) then table.remove(waiting, i)
        elseif now > w.till then
            table.remove(waiting, i)
            log.warn("places: a guest changed " .. w.k.id .. " at " .. w.id .. ", which isn't here")
        end
    end
    util.safe(read_kind, "places.read", k)
    util.safe(send, "places.send")
end

function places.status()
    if role == "host" then return "places: guests' changes made here " .. stats.taken end
    return string.format("places: told the host %d, set like the host's %d", stats.told, stats.set)
end

-- a new world: its objects are new, and what was done in the old one stays there
function places.forget()
    base, tries, water, hold, waiting = {}, {}, {}, {}, {}
    sent, sent_water, here_for = nil, nil, 0.0
    read.at, read.text = nil, nil
end

function places.init(c, r, s, connected)
    role, session = r, s
    peer_live = connected or peer_live
    if c and c.places_sync == false then role = "off" end
    game.on_world_reset(places.forget)
    want, sent, sent_water, here_for = {}, nil, nil, 0.0
    waiting, base, tries, water, hold = {}, {}, {}, {}, {}
end

return places
