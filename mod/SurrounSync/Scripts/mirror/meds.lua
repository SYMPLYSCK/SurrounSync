-- Medical items for treat.lua: what I carry, what each would do for someone, my own condition, and an item applied
-- to my own character the way the game applies it. Decompiled (current pak, 2026-12-23):
--  - a medical item's data asset (/Game/Inventory/Items/DataAssets/Consumables/Medical/DA_*): ItemType
--    Jig.ItemType.MedicalConsumable, CanBeConsumed?, ItemStats (Jig.ConsumableStat.Medical / Radiation / Thirst ..,
--    MaxValue), RemoveMedicalEffects (Bleed, Heavy Bleed, Broken Bone, Infection, Subdue Infection), ConsumeMontage.
--  - its use (hotbar: BP_PlayerCharacter HotBarConsume): BP_JigMultiplayer.SERVER_RequestConsumeItem(uid, 1), then
--    PlayUsingItemMontage(DA, DA.ConsumeMontage, nil), which only plays it (at 1.15). The consume runs the player's
--    JigMP_OnItemConsumed, which calls ConsumeItem(Info) only if CallbackToPlayer? - jig.take passes false, so an
--    item used up for someone else does nothing to me.
--  - ConsumeItem: per stat Hunger&ThirstComponent "Increase Hunger" / IncreaseThirst, MedicalComponent.IncreaseHealth
--    (times the player's own FirstAidMultiplier, capped at MaxHealth, first aid XP), then
--    CLIENT_RemoveMedicalEffect(RemoveMedicalEffects) and Event_RegenerateHealth, RadiationComponent.IncreaseRadiation,
--    StaminaComponent.IncreaseStamina. meds.apply makes the same calls with numbers and names (no game struct passed
--    back in), from this game's own copy of the asset.
--  - MedicalComponent: Health, MaxHealth, Bleed?, HeavyBleed?, BrokenBone?, Infection?; RadiationComponent:
--    CurrentRadiation of MaxRadiation (less = radiated).
-- One copy for the game (peers.lua SHARED).

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local jig = require("mirror.jig")

local meds = {}

local MED_TYPE = "Jig.ItemType.MedicalConsumable"
local RATE = 1.15                   -- PlayUsingItemMontage's play rate
local MIN_S, MAX_S, DEFAULT_S = 1.5, 6.0, 3.0
local CARRIED_S, STATUS_S = 1.0, 0.2
local SKILLS = "/Game/Blueprints/Components/PassiveSkillsComponent.PassiveSkillsComponent_C"
-- RemoveMedicalEffects name -> the status field it clears
local CLEARS = { Bleed = "bleed", ["Heavy Bleed"] = "heavy", ["Broken Bone"] = "bone", Infection = "infected" }
local LETTERS = { bleed = "b", heavy = "h", bone = "f", infected = "i", down = "d", dead = "x", car = "v" }
local WORDS = { { "heavy", "HEAVY BLEEDING" }, { "bleed", "BLEEDING" }, { "bone", "BROKEN BONE" },
                { "infected", "INFECTED" } }

local function str(v)
    local s
    pcall(function() s = v:ToString() end)
    return s
end

-- path -> info (a medical item this game knows), false (an asset that isn't one); a path not loaded is asked again
local infos = {}
local function info(path)
    local c = infos[path]
    if c ~= nil then return c or nil end
    local a = util.find(path)
    if not util.valid(a) then return nil end
    local ok_type, usable = false, false
    pcall(function() ok_type = str(a.ItemType.TagName) == MED_TYPE end)
    pcall(function() usable = a["CanBeConsumed?"] == true end)
    if not (ok_type and usable) then infos[path] = false; return nil end
    local i = { path = path, asset = a, stats = {}, removes = {}, names = {}, heal = 0, rad = 0, price = 0 }
    for _, s in ipairs(jig.fixed_stats(a)) do
        local k = (s.tag or ""):match("^Jig%.ConsumableStat%.(%a+)$")
        if k then
            i.stats[#i.stats + 1] = { kind = k, v = s.max }
            if k == "Medical" then i.heal = i.heal + s.max elseif k == "Radiation" then i.rad = i.rad + s.max end
        end
    end
    pcall(function() util.each(a.RemoveMedicalEffects, function(_, n) local s = str(n:get()); if s then i.names[#i.names + 1] = s; i.removes[s] = true end end) end)
    pcall(function() i.name = str(a.name) end)
    pcall(function() i.price = tonumber(a.Price) or 0 end)
    pcall(function() if util.valid(a.ConsumeMontage) then i.montage = a.ConsumeMontage end end)
    pcall(function() if util.valid(a.ItemRequiredToConsume) then i.needs = jig.full_path(a.ItemRequiredToConsume) end end)
    pcall(function() if util.valid(a.ItemGainedFromConsumption) then i.gains = jig.full_path(a.ItemGainedFromConsumption) end end)
    i.name = (i.name and i.name ~= "") and i.name or (path:match("DA_([%w_]+)$") or path):gsub("_", " ")
    if i.heal == 0 and i.rad <= 0 and #i.names == 0 then infos[path] = false; return nil end
    infos[path] = i
    return i
end
meds._info = info

function meds.is_med(path) return info(path) ~= nil end
function meds.short(path) local i = info(path); return i and i.name or "item" end

local function inv()
    local p, c = game.player(), nil
    if not util.valid(p) then return nil end
    pcall(function() c = p.BP_JigComponent end)
    if not util.valid(c) then pcall(function() c = p.BP_JigMultiplayer end) end
    return util.valid(c) and c or nil
end

-- my medical items: path -> count (read again at most once a second, and after a use)
local carried, carried_at = {}, -math.huge
local paths = {}         -- asset address -> path (jig.item_counts), till the world goes
local function mine()
    local t = os.clock()
    if t - carried_at < CARRIED_S then return carried end
    carried_at, carried = t, {}
    local comp = inv()
    if not comp then return carried end
    local all = jig.item_counts(comp, paths)
    for path, n in pairs(all) do
        local i = info(path)
        if i and not (i.needs and not all[i.needs]) then carried[path] = n end
    end
    return carried
end
function meds.forget() carried_at = -math.huge end

function meds.has(path) return (mine()[path] or 0) > 0 end

-- the pictures of my items paths (a list) as my inventory shows them: path -> its slot's material (the item's own
-- snapshot); an item whose slot widget isn't built has none
function meds.icons(paths)
    local want, out, comp = {}, {}, inv()
    for _, p in ipairs(paths) do want[p] = true end
    if not comp then return out end
    for _, h in ipairs(jig.contents_of(comp)) do
        if h.da and want[h.da] and not out[h.da] then
            local found, mat = {}, nil
            pcall(function() comp:FindItemByUID(jig.guid(h.uid), found) end)
            pcall(function() mat = found.Found.SlotImage:GetDynamicMaterial() end)
            if util.valid(mat) then out[h.da] = mat end
        end
    end
    return out
end

local skills, skills_of = nil, nil
local function my_skills()
    local pc = game.controller()
    if not util.valid(pc) then return nil end
    if skills_of ~= pc or not util.valid(skills) then
        skills, skills_of = nil, pc
        local cls = util.find(SKILLS)
        if cls then pcall(function() skills = pc:GetComponentByClass(cls) end) end
        if not util.valid(skills) then skills = nil end
    end
    return skills
end
-- my First Aid skill's healing multiplier (the game's IncreaseHealth uses the healed player's own)
function meds.first_aid()
    local m
    local s = my_skills()
    if s then pcall(function() m = tonumber(s.FirstAidMultiplier) end) end
    return (m and m > 0) and m or 1.0
end
-- first aid XP for treating someone (what IncreaseHealth gives the one who heals himself: 5-10)
function meds.reward(path)
    local i, s = info(path), my_skills()
    if not (i and i.heal > 0 and s) then return end
    pcall(function() s:AddXP_FirstAid(5 + math.random() * 5) end)
end

-- my condition: { hp, max, bleed, heavy, bone, infected, rad (0-100, 100 clean), down, dead, car }
local status, status_at = nil, -math.huge
local function read_status()
    local p = game.player()
    if not util.valid(p) then return nil end
    local s = { hp = 0, max = 100, rad = 100 }
    local ok = pcall(function()
        local m = p.MedicalComponent
        s.hp, s.max = tonumber(m.Health) or 0, tonumber(m.MaxHealth) or 100
        s.bleed, s.heavy, s.bone, s.infected = m["Bleed?"] == true, m["HeavyBleed?"] == true, m["BrokenBone?"] == true,
            m["Infection?"] == true
    end)
    if not ok then return nil end
    pcall(function()
        local r = p.RadiationComponent
        local cur, max = tonumber(r.CurrentRadiation), tonumber(r.MaxRadiation)
        if cur and max and max > 0 then s.rad = math.max(0, math.min(100, math.floor(cur / max * 100 + 0.5))) end
    end)
    pcall(function() s.dead = p["PlayerDead?"] == true end)
    s.down = require("mirror.downed")._shared.down == true
    local v = require("mirror.vehicles")
    s.car = (v.my_car() or v.my_ride()) and true or false
    return s
end
function meds.status()
    local t = os.clock()
    if t - status_at >= STATUS_S then status, status_at = read_status(), t end
    return status
end

-- "S" line: "<hp> <max> <letters or -> <rad>" (more fields or letters later are ignored by this version)
function meds.status_line()
    local s = meds.status()
    if not s then return nil end
    local f = ""
    for k, l in pairs(LETTERS) do if s[k] then f = f .. l end end
    local chars = {}
    for c in f:gmatch(".") do chars[#chars + 1] = c end
    table.sort(chars)
    return string.format("%d %d %s %d", math.floor(s.hp + 0.5), math.floor(s.max + 0.5),
        #chars > 0 and table.concat(chars) or "-", s.rad)
end

function meds.parse_status(rest)
    local hp, max, f, rad = (rest or ""):match("^(%d+) (%d+) (%S+) (%d+)")
    if not hp then return nil end
    local s = { hp = tonumber(hp), max = math.max(1, tonumber(max)), rad = math.min(100, tonumber(rad)) }
    for k, l in pairs(LETTERS) do s[k] = f:find(l, 1, true) ~= nil end
    return s
end

local function ails(st)
    if not st then return false end
    return st.hp < st.max - 0.5 or st.bleed or st.heavy or st.bone or st.infected or st.rad < 100
end
-- whether anything at all ails someone with status st (nothing: no item would help them)
function meds.ails(st) return st ~= nil and not st.dead and ails(st) and true or false end

-- "42/100 HP, BLEEDING"
function meds.status_words(st)
    local w = { string.format("%d/%d HP", st.hp, st.max) }
    if st.down then w[#w + 1] = "DOWN" end
    for _, p in ipairs(WORDS) do if st[p[1]] then w[#w + 1] = p[2] end end
    if st.rad < 100 then w[#w + 1] = "RADIATION" end
    return table.concat(w, ", ")
end

-- what ails them as the game's HUD effects, in the order the words go: heavy, bleed, bone, infected, rad (the treat
-- menu shows each one's icon)
function meds.status_fx(st)
    local out = {}
    for _, p in ipairs(WORDS) do if st[p[1]] then out[#out + 1] = p[1] end end
    if st.rad < 100 then out[#out + 1] = "rad" end
    return out
end

-- what item i would do for someone with status st, and how much that's worth (0: nothing)
local function value(i, st, mult)
    local s, w = 0, {}
    local heal = math.min(i.heal * mult, math.max(0, st.max - st.hp))
    -- (down: only what heals gets them up - not a splint)
    if st.down and heal < 1 then return 0 end
    if heal >= 1 then s = s + heal * 3; w[#w + 1] = "+" .. math.floor(heal + 0.5) .. " health" end
    if st.heavy and i.removes["Heavy Bleed"] then s = s + 1000; w[#w + 1] = "stops the heavy bleeding" end
    if st.bleed and i.removes.Bleed then s = s + 600; w[#w + 1] = "stops the bleeding" end
    if st.bone and i.removes["Broken Bone"] then s = s + 500; w[#w + 1] = "sets the broken bone" end
    if st.infected and i.removes.Infection then s = s + 800; w[#w + 1] = "cures the infection"
    elseif st.infected and i.removes["Subdue Infection"] then s = s + 200; w[#w + 1] = "slows the infection" end
    local rad = math.min(math.max(0, i.rad), 100 - st.rad)
    if rad >= 1 then s = s + rad * 2; w[#w + 1] = "less radiation" end
    if s <= 0 then return 0 end
    -- (the cheapest that does the same: a large medkit isn't wasted on a scratch)
    s = s - (i.heal * mult - heal) * 0.5 - i.price * 0.1
    return math.max(0.01, s), table.concat(w, ", ")
end

-- what item path would do for someone with status st with my First Aid: its worth (0: nothing) and what it does
function meds.worth(path, st, mult)
    local i = info(path)
    if not (i and st and not st.dead) then return 0 end
    return value(i, st, mult or meds.first_aid())
end
function meds.heals(path) local i = info(path); return i ~= nil and i.heal > 0 end
-- whether path would still do something for me now (read fresh: what they saw of me may be half a second old)
function meds.helps(path)
    status_at = -math.huge
    return meds.worth(path, meds.status()) > 0
end

-- what I carry that would help someone with status st, the best first: { { da, count, does }, .. } (the same list
-- again while st, what I carry and my First Aid stay the same: asked every frame while I look at them; not to be changed)
local opt = {}
function meds.options(st)
    if not (st and not st.dead and ails(st)) then return nil end
    local mult, have = meds.first_aid(), mine()
    if opt.st == st and opt.have == have and opt.mult == mult then return opt.out end
    local out = {}
    for path, n in pairs(have) do
        local v, does = meds.worth(path, st, mult)
        if v > 0 then out[#out + 1] = { da = path, count = n, does = does, v = v } end
    end
    table.sort(out, function(a, b) if a.v ~= b.v then return a.v > b.v end return a.da < b.da end)
    opt = { st = st, have = have, mult = mult, out = out }
    return out
end

-- how long using it on someone takes: its use montage at the game's rate
function meds.use_secs(path)
    local i, len = info(path), nil
    if i and i.montage then pcall(function() len = tonumber(i.montage:GetPlayLength()) end) end
    if not len or len <= 0 then return DEFAULT_S end
    return math.max(MIN_S, math.min(MAX_S, len / RATE))
end

-- the item's use animation on me (anim.lua sends it to the other screens); stopped if I stop early
local playing = nil
function meds.play_use(path)
    local i, p = info(path), game.player()
    if not (i and i.montage and util.valid(p)) then return end
    if pcall(function() p:PlayUsingItemMontage(i.asset, i.montage, nil) end) then playing = i.montage end
end
function meds.stop_use(finished)
    local m = playing
    playing = nil
    if finished or not m then return end
    local p = game.player()
    if util.valid(p) and util.valid(m) then pcall(function() p:StopAnimMontage(m) end) end
end

-- one of it used up from my inventory without its effect on me; true once the count went down by one
function meds.consume(path)
    local comp = inv()
    if not comp then return false, "no inventory" end
    local best, before = nil, 0
    for _, h in ipairs(jig.contents_of(comp)) do
        if h.da == path then
            before = before + (h.count or 1)
            if not best or (h.count or 1) < (best.count or 1) then best = h end
        end
    end
    if not best then return false, "not in the inventory any more" end
    local ok, err = jig.take(comp, best.uid, 1, best.count or 1)
    carried_at = -math.huge
    local after = jig.count_of_item(comp, path)
    if after ~= before - 1 then
        return false, ok and string.format("the game didn't take it (%d -> %d)", before, after) or tostring(err)
    end
    local i = info(path)
    if i and i.gains then
        local uid, e = jig.add_item(comp, i.gains, 1)
        if not uid then log.warn("meds: " .. i.gains .. " after using " .. path .. " couldn't be added: " .. tostring(e)) end
    end
    return true
end

-- one of it back into my inventory (their game couldn't take it)
function meds.give_back(path)
    local comp = inv()
    if not comp then return false end
    local uid, err = jig.add_item(comp, path, 1)
    carried_at = -math.huge
    if not uid then log.warn("meds: giving " .. path .. " back failed: " .. tostring(err)) end
    return uid ~= nil
end

local function call(what, fn)
    local ok, err = pcall(fn)
    if not ok then log.warn("meds: " .. what .. " failed: " .. tostring(err)) end
    return ok
end

-- The item applied to my own character as the game's ConsumeItem does (its order: hunger, thirst, health, effects
-- off, regeneration, radiation, stamina). scale: the healing times this (the healer's First Aid against mine).
-- Returns true and what it did ("+15 health, bleeding stopped"), or false.
function meds.apply(path, scale)
    local i, p = info(path), game.player()
    if not (i and util.valid(p)) then return false end
    local before = read_status()
    if not before then return false end
    scale = math.max(0.25, math.min(4.0, tonumber(scale) or 1.0))
    local by = {}
    for _, s in ipairs(i.stats) do by[s.kind] = (by[s.kind] or 0) + s.v end
    local ht
    pcall(function() ht = p["Hunger&ThirstComponent"] end)
    if by.Hunger and util.valid(ht) then call("hunger", function() ht["Increase Hunger"](ht, by.Hunger) end) end
    if by.Thirst and util.valid(ht) then call("thirst", function() ht:IncreaseThirst(by.Thirst) end) end
    if by.Medical then call("health", function() p.MedicalComponent:IncreaseHealth(by.Medical * scale) end) end
    if #i.names > 0 then
        local names = {}
        for _, n in ipairs(i.names) do names[#names + 1] = FName(n) end
        call("medical effects", function() p.MedicalComponent:CLIENT_RemoveMedicalEffect(names) end)
    end
    call("regeneration", function() p:Event_RegenerateHealth() end)
    if by.Radiation then call("radiation", function() p.RadiationComponent:IncreaseRadiation(by.Radiation) end) end
    if by.Energy then call("stamina", function() p.StaminaComponent:IncreaseStamina(by.Energy) end) end
    status_at = -math.huge
    local after = read_status() or before
    local w = {}
    local d = math.floor(after.hp - before.hp + 0.5)
    if d >= 1 then w[#w + 1] = "+" .. d .. " health" end
    if before.heavy and not after.heavy then w[#w + 1] = "heavy bleeding stopped" end
    if before.bleed and not after.bleed then w[#w + 1] = "bleeding stopped" end
    if before.bone and not after.bone then w[#w + 1] = "bone set" end
    if before.infected and not after.infected then w[#w + 1] = "infection cured"
    elseif before.infected and i.removes["Subdue Infection"] then w[#w + 1] = "infection slowed" end
    if after.rad > before.rad then w[#w + 1] = "less radiation" end
    return true, #w > 0 and table.concat(w, ", ") or nil
end

function meds.reset()
    infos, carried, carried_at, status, status_at, skills, skills_of, playing = {}, {}, -math.huge, nil, -math.huge, nil, nil, nil
    paths, opt = {}, {}
end
-- (the old world's assets and components are gone at a load: read again; one handler however many copies call it)
function meds.init() game.on_world_reset(meds.reset) end

return meds
