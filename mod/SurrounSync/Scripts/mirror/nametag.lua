-- The other player's name above their head.

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local ghost = require("mirror.ghost")
local link = require("mirror.link")
local netq = require("mirror.netq")

local nametag = {}

local WC = "/Script/UMG.WidgetComponent"
local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
local SHELLS = {
    "/Game/JigSInventory/Jigsaw/Widgets/BP_StatTextW.BP_StatTextW_C",
    "/Game/UI/Widgets/Notification/NotificationParentWidget.NotificationParentWidget_C",
}
local FAR = 40000
-- speaking icon next to the ping while the other player talks (plain characters: the game font has no emoji)
local SPEAK = { "<)  ", "<)) ", "<)))", "<)) " }
local speak_frame = 0

local cfg
local made_for = nil
local tag = nil
local check_in = 0.0
local failed = 0

-- their health bar under the name: 0-1 -> its colour (green, yellow under 60 %, red under 30 %)
local function bar_color(f)
    if f < 0.3 then return { R = 0.9, G = 0.18, B = 0.12, A = 0.95 } end
    if f < 0.6 then return { R = 0.95, G = 0.75, B = 0.15, A = 0.95 } end
    return { R = 0.25, G = 0.85, B = 0.3, A = 0.95 }
end
local BAR_W, BAR_H = 64, 5

-- bar: a thin health bar under the text (hidden till nametag.tick has a health to show); without it, or when it
-- can't be made, the text alone
local function with_bar(tree, tb)
    local function new(c) local o; pcall(function() o = StaticConstructObject(StaticFindObject("/Script/UMG." .. c), tree) end); return util.valid(o) and o or nil end
    local vb, box, pb = new("VerticalBox"), new("SizeBox"), new("ProgressBar")
    if not (vb and box and pb) then return nil end
    local ok = pcall(function()
        vb:AddChildToVerticalBox(tb):SetHorizontalAlignment(2)
        box:SetWidthOverride(BAR_W)
        box:SetHeightOverride(BAR_H)
        box:SetContent(pb)
        local s = vb:AddChildToVerticalBox(box)
        s:SetHorizontalAlignment(2)
        s:SetPadding({ Left = 0, Top = 2, Right = 0, Bottom = 0 })
        pb:SetPercent(1.0)
        pb:SetFillColorAndOpacity(bar_color(1.0))
        box:SetVisibility(1)
    end)
    return ok and vb or nil, box, pb
end

function nametag.attach(actor, text, z, size, bar)
    local wbl, pc = util.cdo(WBL), game.controller()
    local wc = StaticFindObject(WC)
    if not (wbl and util.valid(pc) and util.valid(wc)) then error("UMG not ready") end
    local shell
    for _, p in ipairs(SHELLS) do
        local c = StaticFindObject(p)
        if util.valid(c) then shell = c; break end
    end
    if not shell then error("no widget class loaded yet") end
    local w
    pcall(function() w = wbl:Create(pc, shell, pc) end)
    if not util.valid(w) then error("couldn't create the tag widget") end
    local tree = w.WidgetTree
    local tb
    pcall(function() tb = StaticConstructObject(StaticFindObject("/Script/UMG.TextBlock"), tree) end)
    if not util.valid(tb) then error("couldn't create the tag text") end
    pcall(function() tb:SetText(FText(text)) end)
    pcall(function() tb:SetColorAndOpacity({ SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 }) end)
    pcall(function() tb:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.85 }) end)
    pcall(function() tb:SetShadowOffset({ X = 1.5, Y = 1.5 }) end)
    pcall(function() local f = tb.Font; f.Size = size or 15; tb:SetFont(f) end)
    pcall(function() tb:SetJustification(1) end)
    local root, box, pb = nil, nil, nil
    if bar then root, box, pb = with_bar(tree, tb) end
    if not root then box, pb = nil, nil end
    tree.RootWidget = root or tb
    local comp
    local xf = { Translation = { X = 0, Y = 0, Z = z or 115 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
                 Scale3D = { X = 1, Y = 1, Z = 1 } }
    pcall(function() comp = actor:AddComponentByClass(wc, false, xf, false) end)
    if not util.valid(comp) then error("couldn't add the tag component") end
    pcall(function() comp:SetCollisionEnabled(0) end)
    pcall(function() comp:SetGenerateOverlapEvents(false) end)
    pcall(function() comp:SetWidgetSpace(1) end)
    pcall(function() comp:SetDrawAtDesiredSize(true) end)
    pcall(function() comp:SetPivot({ X = 0.5, Y = 1.0 }) end)
    pcall(function() comp:SetWidget(w) end)
    return { comp = comp, text = tb, name = text, shown = true, box = box, bar = pb }
end

function nametag.tick(dt)
    if cfg and cfg.nametags == false then return end
    local g = ghost.get()
    if not g then made_for, tag = nil, nil; return end
    if made_for ~= ghost.generation() and failed < 5 then
        local ok, res = pcall(nametag.attach, g, link.peer_name(), 115, nil, true)
        if ok then
            made_for, tag = ghost.generation(), res
            log.info("nametag: '" .. res.name .. "' above the other player" .. (res.bar and ", with a health bar" or ""))
        else
            failed = failed + 1
            made_for = ghost.generation()
            log.warn("nametag: couldn't make the tag (" .. tostring(res) .. ")")
        end
    end
    check_in = check_in - dt
    if not tag then return end
    -- (hidden at once while my treat menu is up for them: it sits in the middle of the screen, under their tag)
    local okt, tr = pcall(require, "mirror.treat")
    local menu = okt and type(tr) == "table" and tr.menu_up and tr.menu_up() or false
    if menu and tag.shown then tag.shown = false; pcall(function() tag.comp:SetVisibility(false, false) end) end
    local _, talking = require("mirror.voice").talking(dt)
    if check_in > 0 then return end
    check_in = talking and 0.15 or 0.5   -- faster while the speaking icon animates
    local label, color = netq.tag(link.peer_name())
    if talking then
        speak_frame = speak_frame % #SPEAK + 1
        label = label .. "  " .. SPEAK[speak_frame]
    end
    if label ~= tag.name then tag.name = label; pcall(function() tag.text:SetText(FText(label)) end) end
    -- (their health, treat.lua: the bar in 2 % steps, set only when it moves; hidden while it isn't known)
    if tag.bar then
        local f = okt and type(tr) == "table" and tr.health and tr.health() or nil
        local q = f and math.floor(f * 50 + 0.5) or -1
        if q ~= tag.hp then
            tag.hp = q
            pcall(function()
                if q < 0 then tag.box:SetVisibility(1); return end
                tag.bar:SetPercent(q / 50)
                tag.bar:SetFillColorAndOpacity(bar_color(q / 50))
                tag.box:SetVisibility(3)
            end)
        end
    end
    if color ~= tag.color then
        tag.color = color
        pcall(function() tag.text:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 }) end)
    end
    local far = menu or not require("mirror.mysettings").on("nametags")
    if not far then
        pcall(function() far = util.dist(util.vec(g:K2_GetActorLocation()), util.vec(game.player():K2_GetActorLocation())) > FAR end)
    end
    if far == tag.shown then
        tag.shown = not far
        pcall(function() tag.comp:SetVisibility(not far, false) end)
    end
end

-- The ghost goes (a save, a respawn, the game removed it): its tag is hidden now. A ghost waiting for its destroy is
-- only hidden (animgate.destroy), and a screen-space tag on a hidden actor still draws where the ghost was left.
local function drop_tag()
    local t = tag
    made_for, tag = nil, nil
    if t and ghost.get() and util.valid(t.comp) then pcall(function() t.comp:SetVisibility(false, false) end) end
end

local registered = false
-- Respawn/reload: the old world's objects are freed - drop them without touching them.
function nametag.init(c)
    cfg = c
    game.on_world_reset(function() made_for, tag = nil, nil end)
    if not registered then registered = true; ghost.on_destroy(drop_tag) end
end

return nametag
