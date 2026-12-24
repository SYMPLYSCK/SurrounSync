-- The treat menu (user 2026-12-23: "a nice radial menu that pops up when you hold h on them and you can choose which
-- medical items to use and there are descriptions when your hovering over the item"). It is the game's own radial
-- menu (UI_RadialMenu: its ring, segments, highlight and sound) filled with the medical items I could use on a
-- teammate: each with its inventory picture (the item's own slot material, meds.icons) and count, and in the middle
-- what the one pointed at would do for them, how many I have and how long it takes; pointing at nothing, their name
-- and condition. The mouse points the way the game's radial reads it (the cursor, centred when it opens, in
-- game-and-UI input, as BP_PlayerCharacter opens its own); the camera stick points through the radial's custom input.
-- The camera doesn't turn while it's up (look input ignored, given back on close).
-- Under the crosshair, a small line: "H  Treat <name>" while one can be treated, the item and a bar while treating.
-- treat.lua drives both: open / tick / close, hint. One of each per game (every treat.lua copy asks the same one, and
-- only the copy that opened the menu can read or close it).

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")

local treatmenu = {}

local MENU = "/Game/UI/RadialMenu/UI_RadialMenu.UI_RadialMenu_C"
local ICON = "/Game/UI/RadialMenu/UI_RadialIcon.UI_RadialIcon_C"
local SHELL = "/Game/JigSInventory/Jigsaw/Widgets/BP_StatTextW.BP_StatTextW_C"
local UMG = "/Script/UMG."
local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
local WLL = "/Script/UMG.Default__WidgetLayoutLibrary"

local MAX = 8                 -- items on the ring at most (the best ones)
local ICON_SIZE = 84
local DISC, TEXT_W = 196, 160 -- the dark disc in the ring's hole (about 210 across, kit) and the width its text wraps at
local STICK_DZ = 0.45         -- the camera stick past this points
local MOUSE_PX = 6            -- the cursor moved this far after the stick pointed: the mouse points again
local Z_MENU, Z_HINT = 44, 43
-- what ails them, as the game's own medical HUD icons (MedicalUI_HeavyBleed shows bleed02 and MedicalUI_Infection
-- Infection, untinted, kit 2026-12-23; the other three by name), in meds.status_fx's order
local FX = { { "heavy", "/Game/UI/Textures/Medical/bleed02.bleed02" }, { "bleed", "/Game/UI/Textures/Medical/bleed01.bleed01" },
             { "bone", "/Game/UI/Textures/Medical/brokenbone.brokenbone" },
             { "infected", "/Game/UI/Textures/Medical/Infection.Infection" }, { "rad", "/Game/UI/Textures/Medical/rad01.rad01" } }
local FX_PX = 22
-- the pointer (user 2026-12-23: "add a cursor ... otherwise there's no indicator to know where to click"): a white dot
-- in a dark ring where the mouse is, or where the stick points (POINTER_R from the middle)
local POINTER_PX, POINTER_IN, POINTER_R = 18, 10, 120   -- (14 px read small in the kit, 2026-12-23)
local WHITE = { R = 1, G = 1, B = 1, A = 1 }
local DIM = { R = 0.78, G = 0.78, B = 0.78, A = 0.85 }
local SHADOW = { R = 0, G = 0, B = 0, A = 0.85 }

local menu = nil              -- { owner, w, ring, items, idx, title, sub, desc, row, hp, fx, look, stick, mx, my, info }
local hint = nil              -- { owner, w, text, box, bar, shown, pct }

local function new(cls, outer)
    local o
    pcall(function() o = StaticConstructObject(StaticFindObject(UMG .. cls), outer) end)
    return util.valid(o) and o or nil
end

local function label(outer, size, color)
    local t = new("TextBlock", outer)
    if not t then return nil end
    pcall(function() t:SetColorAndOpacity({ SpecifiedColor = color or WHITE, ColorUseRule = 0 }) end)
    pcall(function() t:SetShadowColorAndOpacity(SHADOW) end)
    pcall(function() t:SetShadowOffset({ X = 1, Y = 1 }) end)
    -- (fields changed in the TextBlock's own complete font: a partly filled FSlateFontInfo crashed a paint, names.lua)
    pcall(function() local f = t.Font; f.Size = size; t:SetFont(f) end)
    pcall(function() t:SetJustification(1) end)
    return t
end

local function set(t, s) if t then pcall(function() t:SetText(FText(s)) end) end end

local function centre(slot, x, y)
    pcall(function()
        slot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
        slot:SetAlignment({ X = 0.5, Y = 0.5 })
        slot:SetPosition({ X = x or 0, Y = y or 0 })
        slot:SetAutoSize(true)
    end)
end

local function viewport()
    local wl, x, y, dpi = util.cdo(WLL), nil, nil, 1
    pcall(function() local v = wl:GetViewportSize(game.world()); x, y = tonumber(v.X), tonumber(v.Y) end)
    pcall(function() dpi = tonumber(wl:GetViewportScale(game.world())) or 1 end)
    return x, y, dpi
end

local function mouse()
    local x, y
    pcall(function()
        local v = util.cdo(WLL):GetMousePositionOnViewport(game.world())
        x, y = tonumber(v.X), tonumber(v.Y)
    end)
    return x, y
end

-- the camera stick (gamepad.lua's swap option puts it on the left): x right, y up
local function stick(pc)
    local sw = false
    pcall(function() sw = require("mirror.gamepad").OPT.swap == true end)
    local x, y = 0, 0
    pcall(function() x = tonumber(pc:GetInputAnalogKeyState({ KeyName = FName(sw and "Gamepad_LeftX" or "Gamepad_RightX") })) or 0 end)
    pcall(function() y = tonumber(pc:GetInputAnalogKeyState({ KeyName = FName(sw and "Gamepad_LeftY" or "Gamepad_RightY") })) or 0 end)
    return x, y
end

local function vis(w, v) if w then pcall(function() w:SetVisibility(v) end) end end

-- their condition as icons: true when each thing that ails them has one (else the words show)
local function show_fx(m)
    local fx = m.info.fx
    if not (m.row and fx) then return false end
    local on = {}
    for _, k in ipairs(fx) do
        if not m.fx[k] then return false end
        on[k] = true
    end
    set(m.hp, m.info.hp or "")
    for k, box in pairs(m.fx) do vis(box, on[k] and 4 or 1) end
    return true
end

-- the middle: the item pointed at, or (nil) their name and condition
local function describe(m)
    local it = m.idx and m.items[m.idx]
    if it then
        set(m.title, it.name:upper())
        set(m.sub, string.format("x%d   %.1f s", it.count, it.secs))
        set(m.desc, it.does and (it.does:gsub("^%l", string.upper)) or "Not needed any more")
        vis(m.sub, 4); vis(m.row, 1)
    else
        set(m.title, m.info.title or "")
        if show_fx(m) then
            vis(m.sub, 1); vis(m.row, 4)
        else
            set(m.sub, m.info.status or "")
            vis(m.sub, 4); vis(m.row, 1)
        end
        set(m.desc, "Let go of H on an item to use it, in the middle to cancel")
    end
end

local function icon(m, tree, pc, wbl, cls, it)
    local ic
    pcall(function() ic = wbl:Create(pc, cls, pc) end)
    if not util.valid(ic) then return false end
    pcall(function() ic.IconSize = ICON_SIZE end)
    pcall(function()
        ic.Settings = { AnimationStyle_2_C5857E2F4AC7D5363326C8B5363D9ADD = 0,
                        HighlightColor_7_FCF133C849CA59F3A456E984F1122433 = WHITE,
                        UnhighlightColor_9_20CEE6F940EC3C0A462D609528F7D138 = DIM,
                        ColorTransitionSpeed_12_2636B2604C9B6A366DD018A588954C28 = 0.12 }
    end)
    local ok = false
    pcall(function() m.ring:AddChildToRadialMenu(ic, {}); ok = true end)
    if not ok then return false end
    -- (after it's added: its PreConstruct sets the brush from IconImage, the game's binoculars, when its widget is built)
    -- its tree: SizeBox (the root) > ScaleBox > Overlay > Icon (kit 2026-12-23). The count and a name go on an Overlay
    -- of mine put between the SizeBox and the ScaleBox: inside the ScaleBox they'd shrink with the 512 px picture
    local ov
    pcall(function()
        local root = ic.WidgetTree.RootWidget
        local inner = root:GetContent()
        local o = new("Overlay", ic.WidgetTree)
        if not (o and util.valid(inner)) then return end
        local s = o:AddChildToOverlay(inner)
        s:SetHorizontalAlignment(0); s:SetVerticalAlignment(0)
        if pcall(function() root:SetContent(o) end) then ov = o else pcall(function() root:SetContent(inner) end) end
    end)
    if not (it.mat and pcall(function() ic.Icon:SetBrushResourceObject(it.mat) end)) then
        -- no inventory picture (an item the mod added has no slot widget till the inventory is rebuilt): its name
        pcall(function() ic.Icon:SetVisibility(2) end)
        local t = label(ic.WidgetTree, 12)
        if t and ov then
            pcall(function() t:SetAutoWrapText(true) end)
            set(t, it.name)
            pcall(function() local s = ov:AddChildToOverlay(t); s:SetHorizontalAlignment(0); s:SetVerticalAlignment(2) end)
        end
    end
    local n = label(ic.WidgetTree, 13)
    if n and ov then
        set(n, "x" .. it.count)
        pcall(function() local s = ov:AddChildToOverlay(n); s:SetHorizontalAlignment(3); s:SetVerticalAlignment(3) end)
    end
    return true
end

-- img drawn as a circle: its own complete brush (a partly filled one is never passed), as a rounded box with
-- half-height corners
local function circle(img)
    return pcall(function()
        local b = img.Brush
        b.DrawAs = 4
        b.OutlineSettings.RoundingType = 1
        b.OutlineSettings.Width = 0
        img:SetBrush(b)
    end)
end

-- the row under their name: their health, then an icon for each thing that may ail them (all collapsed till shown).
-- An icon whose texture isn't loaded is left out (show_fx then uses the words when that one ails them)
local function fx_row(m, tree)
    m.fx = {}
    local row = new("HorizontalBox", tree)
    m.hp = row and label(tree, 12, DIM)
    if not (m.hp and pcall(function() local s = row:AddChildToHorizontalBox(m.hp); s:SetVerticalAlignment(2) end)) then return end
    for _, f in ipairs(FX) do
        local tex, img, box = StaticFindObject(f[2]), new("Image", tree), new("SizeBox", tree)
        if util.valid(tex) and img and box and pcall(function()
            img:SetBrushFromTexture(tex, false)
            box:SetWidthOverride(FX_PX); box:SetHeightOverride(FX_PX); box:SetContent(img)
            local s = row:AddChildToHorizontalBox(box)
            s:SetVerticalAlignment(2)
            s:SetPadding({ Left = 5, Top = 0, Right = 0, Bottom = 0 })
            box:SetVisibility(1)
        end) then m.fx[f[1]] = box end
    end
    vis(row, 1)
    m.row = row
end

-- the pointer on the menu's canvas, over everything, its middle at the point it's moved to (m.ptr: its slot)
local function pointer(m, tree, canvas)
    local ov, outer, inner, ob, ib = new("Overlay", tree), new("Image", tree), new("Image", tree), new("SizeBox", tree),
        new("SizeBox", tree)
    if not (ov and outer and inner and ob and ib and circle(outer) and circle(inner)) then return end
    pcall(function()
        outer:SetColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.6 })
        inner:SetColorAndOpacity(WHITE)
        ob:SetWidthOverride(POINTER_PX); ob:SetHeightOverride(POINTER_PX); ob:SetContent(outer)
        ib:SetWidthOverride(POINTER_IN); ib:SetHeightOverride(POINTER_IN); ib:SetContent(inner)
        for _, b in ipairs({ ob, ib }) do
            local s = ov:AddChildToOverlay(b); s:SetHorizontalAlignment(2); s:SetVerticalAlignment(2)
        end
        ov:SetVisibility(3)
        local s = canvas:AddChildToCanvas(ov)
        s:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } })
        s:SetAlignment({ X = 0.5, Y = 0.5 })
        s:SetAutoSize(true)
        s:SetZOrder(100)
        m.ptr = s
    end)
end

local function point_at(m, x, y)
    if not (m.ptr and x and y) or (x == m.px and y == m.py) then return end
    m.px, m.py = x, y
    pcall(function() m.ptr:SetPosition({ X = x, Y = y }) end)
end

local function build(m, pc, wbl)
    local tree = m.w.WidgetTree
    local canvas = tree.RootWidget
    local ov = new("Overlay", tree)
    if not (ov and util.valid(canvas)) then return false end
    -- (a dark disc behind the words, inside the ring's hole: readable over a bright sky)
    local disc, dbox = new("Image", tree), new("SizeBox", tree)
    if disc and dbox and circle(disc) then
        pcall(function()
            disc:SetColorAndOpacity({ R = 0.02, G = 0.02, B = 0.02, A = 0.66 })
            dbox:SetWidthOverride(DISC); dbox:SetHeightOverride(DISC); dbox:SetContent(disc)
            local s = ov:AddChildToOverlay(dbox); s:SetHorizontalAlignment(2); s:SetVerticalAlignment(2)
        end)
    end
    local vb, tbox = new("VerticalBox", tree), new("SizeBox", tree)
    if not (vb and tbox) then return false end
    m.title, m.sub, m.desc = label(tree, 17), label(tree, 12, DIM), label(tree, 12)
    fx_row(m, tree)
    local lines = { m.title, m.sub }
    if m.row then lines[#lines + 1] = m.row end
    lines[#lines + 1] = m.desc
    local ok = pcall(function()
        for i, t in ipairs(lines) do
            local s = vb:AddChildToVerticalBox(t)
            -- (the words fill the box and are centred by their justification: wrapped in a centred slot, a line wraps
            -- at its own last width - "TEST-GUEST" broke at the hyphen, kit; the icon row is centred as it is)
            s:SetHorizontalAlignment(t == m.row and 2 or 0)
            s:SetPadding({ Left = 0, Top = i == 1 and 0 or 3, Right = 0, Bottom = 0 })
        end
        -- (all three wrap inside the disc: a long name, or someone bleeding, infected and irradiated at once)
        for _, t in ipairs({ m.title, m.sub, m.desc }) do pcall(function() t:SetAutoWrapText(true) end) end
        tbox:SetWidthOverride(TEXT_W); tbox:SetContent(vb)
        local s = ov:AddChildToOverlay(tbox); s:SetHorizontalAlignment(2); s:SetVerticalAlignment(2)
        centre(canvas:AddChildToCanvas(ov))
    end)
    if ok then pointer(m, tree, canvas) end
    return ok
end

function treatmenu.is_open(owner) return menu ~= nil and (owner == nil or menu.owner == owner) end

-- the item the radial points at now (its index in items), nil for none
local function pointed(m)
    local i
    pcall(function() i = tonumber(m.ring.Index) end)
    return (i and i >= 0 and i < #m.items) and i + 1 or nil
end

-- open the ring for owner: items { { da, name, count, does, secs, mat }, .. } (the best first), info { title, status }
function treatmenu.open(owner, items, info)
    if menu then return false end
    local pc, wbl, cls, icls = game.controller(), util.cdo(WBL), StaticFindObject(MENU), StaticFindObject(ICON)
    if not (util.valid(pc) and wbl and util.valid(cls) and util.valid(icls) and items[1]) then return false end
    local w
    pcall(function() w = wbl:Create(pc, cls, pc) end)
    if not util.valid(w) then return false end
    local m = { owner = owner, w = w, items = {}, info = info or {} }
    for i = 1, math.min(#items, MAX) do m.items[i] = items[i] end
    local ok = pcall(function()
        m.ring = w.UMG_RadialMenu
        w:AddToViewport(Z_MENU)
        m.ring:ClearChildren()
        m.ring.UseDeadzoneEvents = true          -- the middle points at nothing: cancel
        m.ring.bUseCustomInput = false
        m.ring:UpdateSegments(#m.items)
    end)
    local n = 0
    if ok then for _, it in ipairs(m.items) do if icon(m, w.WidgetTree, pc, wbl, icls, it) then n = n + 1 end end end
    if not (ok and n == #m.items and build(m, pc, wbl)) then
        pcall(function() w:RemoveFromParent() end)
        log.warn("treatmenu: couldn't build the radial menu (" .. n .. "/" .. #m.items .. " items)")
        return false
    end
    -- (as the game opens its own: game-and-UI input on it, the cursor in the middle; and the camera held still)
    pcall(function() wbl:SetInputMode_GameAndUIEx(pc, w, 2, false, false) end)
    local vx, vy, dpi = viewport()
    if vx and vy then
        pcall(function() pc:SetMouseLocation(math.floor(vx / 2), math.floor(vy / 2)) end)
        point_at(m, vx / dpi / 2, vy / dpi / 2)
    end
    m.look = pcall(function() pc:SetIgnoreLookInput(true) end)
    pcall(function() m.ring:SetIndex(-1) end)
    menu = m
    describe(m)
    if hint then pcall(function() hint.w:SetVisibility(1) end); hint.shown = nil end
    return true
end

-- each frame while it's up: the item pointed at (its index in items), or nil for none
function treatmenu.tick(owner, info)
    local m = menu
    if not m or m.owner ~= owner then return nil end
    if not util.valid(m.w) then menu = nil; return nil end
    if info then m.info = info end
    local pc = game.controller()
    local x, y = stick(pc)
    if x * x + y * y >= STICK_DZ * STICK_DZ then
        -- (screen y runs down; the radial's custom input skips its own mouse read)
        local d = { X = x, Y = -y }
        pcall(function() m.ring.bUseCustomInput = true; m.ring:SetCustomInput(d); m.ring:SetInputDirection(d) end)
        m.stick = true
        m.mx, m.my = mouse()
        -- (the pointer the stick's way, at the items' ring; the canvas is in the viewport's own units, as the mouse)
        local vx, vy, dpi = viewport()
        local len = math.sqrt(x * x + y * y)
        if vx then point_at(m, vx / dpi / 2 + x / len * POINTER_R, vy / dpi / 2 - y / len * POINTER_R) end
    elseif m.stick then
        local mx, my = mouse()
        if mx and m.mx and math.abs(mx - m.mx) + math.abs(my - m.my) > MOUSE_PX then
            m.stick = false
            pcall(function() m.ring.bUseCustomInput = false end)
        end
    end
    if not m.stick then point_at(m, mouse()) end
    local i = pointed(m)
    if i ~= m.idx or info then m.idx = i; describe(m) end
    return i
end

-- close it (owner nil: whoever has it): the item pointed at, or nil. gone: the world went (its controller with it,
-- the next one's input is the next world's)
function treatmenu.close(owner, gone)
    local m = menu
    if not m or (owner and m.owner ~= owner) then return nil end
    menu = nil
    -- (read now: the radial's own tick may have moved it since mine)
    local picked = not gone and util.valid(m.w) and pointed(m) or nil
    local pc = game.controller()
    if not gone and util.valid(pc) then
        if m.look then pcall(function() pc:SetIgnoreLookInput(false) end) end
        -- (not over a menu that came up meanwhile - the pause menu, the inventory: it set its own input)
        local cursor = false
        pcall(function() cursor = pc.bShowMouseCursor == true end)
        if not cursor then pcall(function() util.cdo(WBL):SetInputMode_GameOnly(pc, false) end) end
    end
    pcall(function() m.w:RemoveFromParent() end)
    return picked
end

local function make_hint()
    local pc, wbl, shell = game.controller(), util.cdo(WBL), StaticFindObject(SHELL)
    if not (util.valid(pc) and wbl and util.valid(shell)) then return nil end
    local w
    pcall(function() w = wbl:Create(pc, shell, pc) end)
    if not util.valid(w) then return nil end
    local tree = w.WidgetTree
    local canvas, vb = new("CanvasPanel", tree), new("VerticalBox", tree)
    local text, box, bar = label(tree, 15), new("SizeBox", tree), new("ProgressBar", tree)
    if not (canvas and vb and text and box and bar) then return nil end
    local ok = pcall(function()
        tree.RootWidget = canvas
        vb:AddChildToVerticalBox(text):SetHorizontalAlignment(2)
        box:SetWidthOverride(150); box:SetHeightOverride(4); box:SetContent(bar)
        local s = vb:AddChildToVerticalBox(box)
        s:SetHorizontalAlignment(2)
        s:SetPadding({ Left = 0, Top = 4, Right = 0, Bottom = 0 })
        bar:SetFillColorAndOpacity({ R = 0.3, G = 0.85, B = 0.35, A = 0.95 })
        box:SetVisibility(1)
        centre(canvas:AddChildToCanvas(vb), 0, 70)
        w:AddToViewport(Z_HINT)
        w:SetVisibility(1)
    end)
    if not ok then pcall(function() w:RemoveFromParent() end); return nil end
    return { w = w, text = text, box = box, bar = bar }
end

-- the line under the crosshair for owner: text (nil: hidden), progress 0-1 (nil: no bar). Hidden while the menu is up.
function treatmenu.hint(owner, text, progress)
    if not text then
        if hint and hint.owner == owner and hint.shown then
            pcall(function() hint.w:SetVisibility(1) end)
            hint.shown, hint.owner = nil, nil
        end
        return
    end
    if menu then return end
    if hint and hint.owner and hint.owner ~= owner and hint.shown then return end
    if not (hint and util.valid(hint.w)) then hint = make_hint(); if not hint then return end end
    hint.owner = owner
    if hint.shown ~= text then
        set(hint.text, text)
        if not hint.shown then pcall(function() hint.w:SetVisibility(3) end) end
        hint.shown = text
    end
    local q = progress and math.floor(progress * 100 + 0.5) or -1
    if q ~= hint.pct then
        hint.pct = q
        pcall(function()
            if q < 0 then hint.box:SetVisibility(1); return end
            hint.bar:SetPercent(q / 100); hint.box:SetVisibility(3)
        end)
    end
end

-- the world went (its widgets with it) or co-op stopped
function treatmenu.reset()
    if menu then treatmenu.close(nil, true) end
    if hint then pcall(function() hint.w:RemoveFromParent() end) end
    hint = nil
end

local inited = false
function treatmenu.init()
    if inited then return end
    inited = true
    game.on_world_reset(treatmenu.reset)
    -- (the game took every widget off the screen: ours are gone; the camera given back, the input left to the game)
    game.on_widgets_cleared(function()
        local m = menu
        menu, hint = nil, nil
        if m and m.look then pcall(function() game.controller():SetIgnoreLookInput(false) end) end
    end)
end

treatmenu._consts = { MAX = MAX, STICK_DZ = STICK_DZ }

return treatmenu
