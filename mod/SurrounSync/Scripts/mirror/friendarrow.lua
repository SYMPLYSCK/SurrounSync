-- The friend arrow (user 2026-12-29: "the little friend arrow that moves along the screens edge showing friend location
-- but only a small arrow nothing else no names or distance"): one small arrow per other player, in the colour of their
-- dot on the minimap, sliding along the screen's edge in their direction. It shows only while they are out of view and
-- hides under the big map, a menu, and when they stand next to me. MY SETTINGS -> NAME TAGS has its switch.
--
-- The direction comes from the camera's own axes, not from the engine's projection: that needs an out parameter each
-- frame and mirrors everybody behind the camera. In front, the arrow sits where the line from the screen's middle to
-- the friend leaves the screen; behind, it moves down to the bottom edge, so it never jumps from side to side.
-- Who is here and their colours come from minimap.lua (one scan for both).

local log = require("mirror.log")
local util = require("mirror.util")
local game = require("mirror.game")
local minimap = require("mirror.minimap")

local friendarrow = {}

local WBL = "/Script/UMG.Default__WidgetBlueprintLibrary"
local WLL = "/Script/UMG.Default__WidgetLayoutLibrary"
local SHELL = "/Game/JigSInventory/Jigsaw/Widgets/BP_StatTextW.BP_StatTextW_C"
local ARROW_TEX = "/Game/Blueprints/MinimapSystem/Texture/T_Player.T_Player"   -- points up; loaded with the game's map
local UMG = "/Script/UMG."

local SIZE, LINE = 21, 3          -- px: the arrow; the dark edge around it (readable on a bright sky)
local DARK = { R = 0.0, G = 0.0, B = 0.0, A = 0.7 }
local INSET, BOTTOM = 30, 78      -- px from the screen's edges to its middle; at the bottom it stays above the hotbar
local MAX = require("mirror.version").MAX_PLAYERS - 1   -- the other players
local Z = 40                      -- over the minimap (39), under the treat menu (43, 44)
local SHOW_AT, HIDE_AT = 1.0, 0.92   -- out of view past 1 (the screen's edge); shown, it stays until they're well inside
local NEAR, NEAR_GAP = 400.0, 100.0  -- cm from the camera: closer (next to me, in my car) no arrow
local LENS_EVERY, BUILD_EVERY = 0.2, 2.0
local NUDGE_PX, NUDGE_DEG = 0.5, 0.5
local COLLAPSED, HIT_INVISIBLE = 1, 3

local view = { w = nil, built_for = nil, arrows = nil, broken = false }
local build_in, lens_in = 0.0, 0.0
local lens = nil                  -- { hw, up, down: px from the screen's middle to the arrow's path; th, tv: tan of half the view angles }

-- Which way the friend at l is on the screen of a camera at c turned r: x right, y down (a unit vector); how far out of
-- view (1 = on the screen's edge, huge = behind the camera); how far away (cm)
function friendarrow.aim(c, r, l, th, tv)
    local dx, dy, dz = l.X - c.X, l.Y - c.Y, l.Z - c.Z
    local d = math.sqrt(dx * dx + dy * dy + dz * dz)
    if d < 1 then return 0, 1, 0, d end
    dx, dy, dz = dx / d, dy / d, dz / d
    local p, y, o = math.rad(r.Pitch or 0), math.rad(r.Yaw or 0), math.rad(r.Roll or 0)
    local sp, cp, sy, cy, so, co = math.sin(p), math.cos(p), math.sin(y), math.cos(y), math.sin(o), math.cos(o)
    -- the camera's axes (FRotationMatrix)
    local fwd = dx * cp * cy + dy * cp * sy + dz * sp
    local right = dx * (so * sp * cy - co * sy) + dy * (so * sp * sy + co * cy) - dz * so * cp
    local up = -dx * (co * sp * cy + so * sy) + dy * (cy * so - co * sp * sy) + dz * co * cp
    local out = math.huge
    if fwd > 0.01 then out = math.max(math.abs(right) / (fwd * th), math.abs(up) / (fwd * tv)) end
    -- behind me on the ground (0 beside me, 1 straight behind), however far up or down I look
    local b = math.max(0, -(dx * cy + dy * sy))
    local sx, sdown = right, (1 - b) * -up + b
    local n = math.sqrt(sx * sx + sdown * sdown)
    if n < 1e-3 then return 0, 1, out, d end
    return sx / n, sdown / n, out, d
end

-- where a line from the screen's middle in direction (x, y) meets a box that reaches hw to the sides, up and down
function friendarrow.edge(x, y, hw, up, down)
    local k = math.huge
    if x ~= 0 then k = hw / math.abs(x) end
    if y ~= 0 then k = math.min(k, (y < 0 and up or down) / math.abs(y)) end
    return x * k, y * k
end

local function camera()
    local c, r
    pcall(function()
        local cm = game.controller().PlayerCameraManager
        c, r = cm:GetCameraLocation(), cm:GetCameraRotation()
    end)
    if c and r and type(c.X) == "number" and type(r.Yaw) == "number" then return c, r end
end

local function read_lens(dt)
    lens_in = lens_in - dt
    if lens and lens_in > 0 then return true end
    lens_in = LENS_EVERY
    local w, h, dpi, fov
    pcall(function()
        local wl = util.cdo(WLL)
        local v = wl:GetViewportSize(game.world())
        w, h = tonumber(v.X), tonumber(v.Y)
        dpi = tonumber(wl:GetViewportScale(game.world()))
    end)
    pcall(function() fov = tonumber(game.controller().PlayerCameraManager:GetFOVAngle()) end)
    if not (w and h and w > 0 and h > 0) then lens = nil; return false end
    if not dpi or dpi <= 0 then dpi = 1 end
    if not fov or fov < 1 or fov > 170 then fov = 90 end
    local th = math.tan(math.rad(fov) / 2)
    lens = { hw = math.max(1, w / dpi / 2 - INSET), up = math.max(1, h / dpi / 2 - INSET),
             down = math.max(1, h / dpi / 2 - BOTTOM), th = th, tv = th * h / w }
    return true
end

local function new(cls, outer)
    local o
    pcall(function() o = StaticConstructObject(StaticFindObject(UMG .. cls), outer) end)
    if not util.valid(o) then error("couldn't create " .. cls) end
    return o
end

local function build()
    local wbl, pc, shell, tex = util.cdo(WBL), game.controller(), StaticFindObject(SHELL), StaticFindObject(ARROW_TEX)
    if not (wbl and util.valid(pc) and util.valid(shell) and util.valid(tex)) then return false end
    local w
    pcall(function() w = wbl:Create(pc, shell, pc) end)
    if not util.valid(w) then return false end
    local tree = w.WidgetTree
    local root = new("CanvasPanel", tree)
    tree.RootWidget = root
    local arrows = {}
    for i = 1, MAX do
        -- the arrow over a dark one a little larger, turned and moved as one
        local box, edge, img = new("Overlay", tree), new("Image", tree), new("Image", tree)
        for _, o in ipairs({ edge, img }) do
            o:SetBrushFromTexture(tex, false)
            local os = box:AddChildToOverlay(o)
            os:SetHorizontalAlignment(0)   -- (fill)
            os:SetVerticalAlignment(0)
            if o == img then os:SetPadding({ Left = LINE, Top = LINE, Right = LINE, Bottom = LINE }) end
        end
        edge:SetColorAndOpacity(DARK)
        box:SetRenderTransformPivot({ X = 0.5, Y = 0.5 })
        box:SetVisibility(COLLAPSED)
        local s = root:AddChildToCanvas(box)
        s:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
        s:SetAlignment({ X = 0.5, Y = 0.5 })
        s:SetSize({ X = SIZE + 2 * LINE, Y = SIZE + 2 * LINE })
        arrows[i] = { box = box, img = img, slot = s }
    end
    root:SetVisibility(HIT_INVISIBLE)
    w:AddToViewport(Z)
    view.w, view.built_for, view.arrows = w, util.addr(pc), arrows
    log.info("friendarrow: ready")
    return true
end

local function drop_view()
    local old = view.w
    view.w, view.built_for, view.arrows = nil, nil, nil
    if util.valid(old) then pcall(function() old:RemoveFromParent() end) end
end

local function view_ok(dt)
    if view.broken then return false end
    local pc = game.controller()
    if not util.valid(pc) then return false end
    if util.valid(view.w) and view.built_for == util.addr(pc) then return true end
    drop_view()
    build_in = build_in - dt
    if build_in > 0 then return false end
    build_in = BUILD_EVERY
    local ok, built = pcall(build)
    if not ok then
        view.broken = true
        log.warn("friendarrow: couldn't build the arrow (" .. tostring(built) .. ")")
        return false
    end
    return built == true
end

local function hide(s)
    if not s.on then return end
    s.on = false
    pcall(function() s.box:SetVisibility(COLLAPSED) end)
end

local function hide_all()
    if not view.arrows then return end
    for _, s in ipairs(view.arrows) do if s.on then
        if not util.valid(view.w) then return end
        hide(s)
    end end
end

local function place(s, m, c, r)
    local l = m and m.color and minimap.mate_at(m)
    if not l then hide(s); return end
    local x, y, out, d = friendarrow.aim(c, r, l, lens.th, lens.tv)
    if d < (s.on and NEAR or NEAR + NEAR_GAP) or out < (s.on and HIDE_AT or SHOW_AT) then hide(s); return end
    if s.color ~= m.color then
        s.color = m.color
        pcall(function() s.img:SetColorAndOpacity(m.color) end)
    end
    local px, py = friendarrow.edge(x, y, lens.hw, lens.up, lens.down)
    if not s.x or math.abs(px - s.x) + math.abs(py - s.y) > NUDGE_PX then
        s.x, s.y = px, py
        pcall(function() s.slot:SetPosition({ X = px, Y = py }) end)
    end
    local deg = math.deg(math.atan(x, -y))   -- clockwise from up, as the texture points
    if not s.deg or math.abs(deg - s.deg) > NUDGE_DEG then
        s.deg = deg
        pcall(function() s.box:SetRenderTransformAngle(deg) end)
    end
    if not s.on then s.on = true; pcall(function() s.box:SetVisibility(HIT_INVISIBLE) end) end
end

function friendarrow.tick(dt)
    dt = dt or 1 / 30
    local mates = util.valid(game.player()) and minimap.mates() or nil
    if not mates or #mates == 0 or not require("mirror.mysettings").on("arrow") or minimap.covered() then
        hide_all()
        return
    end
    if not view_ok(dt) then return end
    local c, r = camera()
    if not c or not read_lens(dt) then hide_all(); return end
    for i, s in ipairs(view.arrows) do place(s, mates[i], c, r) end
end

local function forget_world()
    drop_view()
    lens, lens_in, build_in = nil, 0.0, 0.0
    view.broken = false   -- (a build that failed is tried again in the next world)
end

function friendarrow.init()
    game.on_tick(function(dt) util.safe(friendarrow.tick, "friendarrow.tick", dt) end)
    game.on_world_reset(forget_world)
    -- a death takes every widget off the screen with the same controller (notify.lua): build it again
    game.on_widgets_cleared(drop_view)
end

friendarrow._test = { view = view }

return friendarrow
