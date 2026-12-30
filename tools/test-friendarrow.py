"""The friend arrow (mirror/friendarrow.lua) with the real minimap.lua and mysettings.lua behind it, on stand-in UMG
widgets: which way it points and where on the screen's edge it sits for a friend anywhere around the camera, that it
never jumps while the view turns, when it shows and hides, one per player in their minimap colour, and that a world
change or a death never touches a freed widget. How it looks is not checked (that needs the game).

    PYTHONPATH=tools/testpkg python tools/test-friendarrow.py
"""
import math
import os
import sys
import tempfile

try:
    from lupa import lua54
except ImportError:
    print("needs lupa: pip install --target tools/testpkg lupa, then PYTHONPATH=tools/testpkg")
    sys.exit(2)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS = os.path.join(ROOT, "mod", "SurrounSync", "Scripts")
fails = []


def check(cond, what):
    print(("  ok   " if cond else "  FAIL ") + what)
    if not cond:
        fails.append(what)


SETUP = r'''
local scripts, dir = ...
package.path = scripts .. "\\?.lua;" .. scripts .. "\\mirror\\?.lua;" .. package.path
LOG = {}
local function out(lvl) return function(m) LOG[#LOG + 1] = lvl .. " " .. tostring(m) end end
package.preload["mirror.log"] = function()
    return { info = out("INFO"), warn = out("WARN"), error = out("ERROR"), debug = function() end,
             every = function(_, _, m) LOG[#LOG + 1] = "ERROR " .. tostring(m) end }
end
local noop = setmetatable({}, { __index = function() return function() end end })
package.preload["mirror.crumb"] = function() return noop end
package.preload["mirror.link"] = function() return { dir = function() return dir end } end

-- stand-in UObjects: any capitalised field is another stand-in (cached); calling one records the call on its owner.
-- FREED: calls on an object the engine has freed (a crash in the game)
local MT, nid = {}, 0
FREED = {}
CALLS = 0
local function fake(name)
    nid = nid + 1
    return setmetatable({ __name = name, __id = nid, props = {} }, MT)
end
ME, CAM = { X = 0, Y = 0, Z = 0 }, { X = 0, Y = 0, Z = 0 }
ROT = { Pitch = 0, Yaw = 0, Roll = 0 }
FOV, VIEW, DPI = 90, { X = 1920, Y = 1080 }, 1
NO_TEX = false
local SPECIAL = {
    IsValid = function(o) return not o.dead end,
    GetAddress = function(o) return o.__id end,
    ["IsGPSEquipped?"] = function(o, res) res["GPS?"] = false end,
    K2_GetActorLocation = function(o) return o.loc or ME end,
    GetControlRotation = function() return ROT end,
    GetCameraLocation = function() CALLS = CALLS + 1; return CAM end,
    GetCameraRotation = function() return ROT end,
    GetFOVAngle = function() return FOV end,
    GetViewportSize = function() return VIEW end,
    GetViewportScale = function() return DPI end,
}
GHOSTS = {}
package.preload["mirror.peers"] = function()
    return { each = function(name, fn)
        for _, a in ipairs(GHOSTS) do fn({ get = function() if not a.dead then return a end end }) end
    end }
end
MT.__index = function(o, k)
    if SPECIAL[k] then return SPECIAL[k] end
    if type(k) == "string" and k:match("^[A-Z]") then
        local c = fake(o.__name .. "." .. k)
        c.__method, c.__owner = k, o
        rawset(o, k, c)
        return c
    end
end
MT.__call = function(f, self, ...)
    if type(self) == "table" and getmetatable(self) == MT and f.__method then
        if self.gone then FREED[#FREED + 1] = self.__name .. ":" .. f.__method end
        self.props[f.__method] = { ... }
        if f.__method == "GetComponentByClass" then return COMP end
        if f.__method == "Create" then MADE = fake("Widget"); return MADE end
        if f.__method == "AddChildToCanvas" then local s = fake("Slot"); s.child = ...; SLOTS[#SLOTS + 1] = s; return s end
    end
    return fake("ret")
end
SLOTS = {}
function StaticFindObject(p) local o = fake(p); if NO_TEX and p:find("T_Player") then o.dead = true end; return o end
function StaticConstructObject(cls, outer) return fake(cls.__name) end
function FText(s) return s end
function FName(s) return s end
function FindFirstOf() end
function FindAllOf() end

PLAYER, PC, COMP = fake("Player"), fake("Controller"), fake("MinimapComp")
rawset(COMP, "MapToggled", false)
rawset(PC, "bShowMouseCursor", false)
RESETS, CLEARED, TICKS = {}, {}, {}
package.preload["mirror.game"] = function()
    return {
        player = function() return PLAYER end, controller = function() return PC end, world = function() return PC end,
        keybind = function() end,
        on_tick = function(fn) TICKS[#TICKS + 1] = fn end,
        on_world_reset = function(fn) RESETS[#RESETS + 1] = fn end,
        on_widgets_cleared = function(fn) CLEARED[#CLEARED + 1] = fn end,
    }
end
MM, MS, FA = require("mirror.minimap"), require("mirror.mysettings"), require("mirror.friendarrow")
MM.init(); FA.init()
function TICK(n, dt) for _ = 1, n or 1 do for _, f in ipairs(TICKS) do f(dt or 1 / 60) end end end
function GHOST(x, y, z) local g = fake("Ghost"); g.loc = { X = x, Y = y, Z = z or 0 }; return g end
function ARROW(i) return FA._test.view.arrows and FA._test.view.arrows[i or 1] end
function ON(i) local a = ARROW(i); return a ~= nil and a.on == true and a.box.props.SetVisibility[1] == 3 end
function AT(i) local p = ARROW(i).slot.props.SetPosition[1]; return p.X, p.Y end
function DEG(i) return ARROW(i).box.props.SetRenderTransformAngle[1] end
function COLOR(i) local c = ARROW(i).img.props.SetColorAndOpacity[1]; return c.R, c.G, c.B end
-- the engine frees a world's widgets
function FREE() local v = FA._test.view; if v.w then v.w.dead, v.w.gone = true, true
    for _, a in ipairs(v.arrows) do for _, o in ipairs({ a.box, a.img, a.slot }) do o.dead, o.gone = true, true end end end end
'''

HW, UP, DOWN = 960 - 30, 540 - 30, 540 - 78   # half of 1920 x 1080 less the insets (the bottom: above the hotbar)


def make(ghosts=""):
    L = lua54.LuaRuntime()
    L.execute(SETUP, SCRIPTS, tempfile.mkdtemp(prefix="fa-"))
    if ghosts:
        L.execute("GHOSTS = { %s }; TICK(2)" % ghosts)
    return L


def turned(a, b):
    return abs((a - b + 180) % 360 - 180)


def around(deg, dist=5000.0, z=0.0):
    a = math.radians(deg)
    return "GHOST(%f, %f, %f)" % (dist * math.cos(a), dist * math.sin(a), z)


def direction():
    print("direction (looking north, a friend all around)")
    for deg, want, where in ((90, 90, "right"), (-90, -90, "left"), (180, 180, "behind: bottom")):
        L = make(around(deg))
        check(L.eval("ON()") is True and turned(L.eval("DEG()"), want) < 1, "%s: the arrow turned %d (%.1f)" % (where, want, L.eval("DEG()")))
    L = make(around(90))
    x, y = L.eval("AT()")
    check(abs(x - HW) < 1 and abs(y) < 1, "right: the middle of the right edge (%.0f, %.0f)" % (x, y))
    L = make(around(180))
    x, y = L.eval("AT()")
    check(abs(x) < 1 and abs(y - DOWN) < 1, "straight behind: the middle of the bottom edge, above the hotbar (%.0f, %.0f)" % (x, y))
    L = make(around(135))
    x, y = L.eval("AT()")
    check(x > 0 and y > 0, "behind to the right: down and right (%.0f, %.0f)" % (x, y))
    L = make("GHOST(300, 0, 5000)")
    check(L.eval("ON()") is True and turned(L.eval("DEG()"), 0) < 5 and abs(L.eval("AT()")[1] + UP) < 1,
          "far above me: the top edge, pointing up")
    L = make("GHOST(-300, 0, 5000)")
    check(L.eval("ON()") is True and turned(L.eval("DEG()"), 0) < 5, "...and a step behind that spot still up, not down")
    L = make("GHOST(300, 0, -5000)")
    check(turned(L.eval("DEG()"), 180) < 5, "far below me: the bottom edge, pointing down")
    # looking the other way: the same friend is on the other side
    L = lua54.LuaRuntime()
    L.execute(SETUP, SCRIPTS, tempfile.mkdtemp(prefix="fa-"))
    L.execute("ROT.Yaw = 180; GHOSTS = { %s }; TICK(2)" % around(90))
    check(turned(L.eval("DEG()"), -90) < 1, "facing south, a friend in the east is on the left")


def smooth():
    print("turning the view")
    for pitch in (0, -45, 45, -80, 80):
        L = make(around(0))
        L.execute("ROT.Pitch = %d" % pitch)
        last, worst, off_edge, shown = None, 0.0, 0, 0
        for i in range(0, 1440):
            L.execute("ROT.Yaw = %f; TICK()" % (i / 4.0))
            if not L.eval("ON()"):
                last = None
                continue
            shown += 1
            x, y = L.eval("AT()")
            lim = UP if y < 0 else DOWN
            if not (abs(abs(x) - HW) < 1.5 and abs(y) <= lim + 1.5 or abs(abs(y) - lim) < 1.5 and abs(x) <= HW + 1.5):
                off_edge += 1
            if last:
                worst = max(worst, math.hypot(x - last[0], y - last[1]))
            last = (x, y)
        check(shown > 700 and off_edge == 0, "pitch %d, once around: always on the edge while shown (%d of 1440)" % (pitch, shown))
        check(worst < 60, "pitch %d: no jumps, at most %.0f px for a quarter degree" % (pitch, worst))


def in_view():
    print("in view or not")
    L = make(around(0))
    check(not L.eval("ON()"), "a friend straight ahead: no arrow")
    L.execute("ROT.Yaw = -44; TICK()")
    check(not L.eval("ON()"), "...still inside the 90 degree view: none")
    L.execute("ROT.Yaw = -46; TICK()")
    check(L.eval("ON()") is True, "just out of view: the arrow")
    x, y = L.eval("AT()")
    check(abs(x - HW) < 1 and abs(y) < 1, "...where they left the screen (%.0f, %.0f)" % (x, y))
    L.execute("ROT.Yaw = -44.5; TICK()")
    check(L.eval("ON()") is True, "back by a hair: it stays (no flicker at the edge)")
    L.execute("ROT.Yaw = -40; TICK()")
    check(not L.eval("ON()"), "well in view: gone")
    # aiming down sights narrows the view
    L.execute("ROT.Yaw = -30; TICK(20)")
    check(not L.eval("ON()"), "30 degrees off: in view")
    L.execute("FOV = 40; TICK(20)")
    check(L.eval("ON()") is True, "...zoomed in: out of view")
    # next to me
    L = make("GHOST(0, 300)")
    check(not L.eval("ON()"), "a friend 3 m beside me: no arrow")
    L.execute("GHOSTS[1].loc.Y = 600; TICK()")
    check(L.eval("ON()") is True, "6 m: the arrow")
    L.execute("GHOSTS[1].loc.Y = 450; TICK()")
    check(L.eval("ON()") is True, "4.5 m: still there (no flicker)")
    # another screen: a 4K screen at UI scale 2 is the same layout, a wide one reaches further
    L = make(around(90))
    L.execute("VIEW = { X = 3840, Y = 2160 }; DPI = 2; TICK(20)")
    x, _ = L.eval("AT()")
    check(abs(x - HW) < 1, "4K with UI scale 2: the same spot (%.0f)" % x)
    L.execute("VIEW = { X = 3440, Y = 1440 }; DPI = 1; TICK(20)")
    x, _ = L.eval("AT()")
    check(abs(x - (1720 - 30)) < 1, "ultrawide: its own edge (%.0f)" % x)


def hiding():
    print("when it hides")
    L = make(around(90))
    check(L.eval("ON()") is True, "shown")
    L.execute("rawset(PC, 'bShowMouseCursor', true); TICK()")
    check(not L.eval("ON()"), "a menu open (cursor up): hidden")
    L.execute("rawset(PC, 'bShowMouseCursor', false); TICK()")
    check(L.eval("ON()") is True, "closed: back")
    L.execute("rawset(COMP, 'MapToggled', true); TICK(12)")
    check(not L.eval("ON()"), "the big map: hidden")
    L.execute("rawset(COMP, 'MapToggled', false); TICK(12)")
    check(L.eval("ON()") is True, "closed: back")
    L.execute("MS.toggle('arrow'); TICK()")
    check(not L.eval("ON()"), "switched off: hidden at once")
    n = L.eval("CALLS")
    L.execute("TICK(60)")
    check(L.eval("CALLS") == n, "...and the camera isn't read any more")
    L.execute("MS.toggle('arrow'); TICK()")
    check(L.eval("ON()") is True, "switched on again")
    L.execute("GHOSTS[1].dead = true; TICK()")
    check(not L.eval("ON()"), "the friend's character is gone: hidden the same frame")
    L.execute("TICK(40)")
    n = L.eval("CALLS")
    L.execute("TICK(60)")
    check(L.eval("CALLS") == n, "nobody here: the camera isn't read")
    A = make()
    A.execute("TICK(120)")
    check(A.eval("FA._test.view.w") is None and A.eval("CALLS") == 0, "alone from the start: no widget made, no camera read")


def players():
    print("several friends")
    L = make(", ".join((around(90), around(-90), around(180))))
    check(all(L.eval("ON(%d)" % i) for i in (1, 2, 3)), "three friends: three arrows")
    check(turned(L.eval("DEG(1)"), 90) < 1 and turned(L.eval("DEG(2)"), -90) < 1 and turned(L.eval("DEG(3)"), 180) < 1,
          "...each towards its own")
    colors = [tuple(L.eval("COLOR(%d)" % i)) for i in (1, 2, 3)]
    check(len(set(colors)) == 3, "...each in its own colour")
    mates = [tuple(L.eval("(function(c) return c.R, c.G, c.B end)(MM.mates()[%d].color)" % i)) for i in (1, 2, 3)]
    check(colors == mates, "...the colour of their minimap dot")
    L.execute("GHOSTS[1].dead = true; TICK(40)")
    check(L.eval("ON(1)") and L.eval("ON(2)") and not L.eval("ON(3)"), "one leaves: two arrows")
    check([tuple(L.eval("COLOR(%d)" % i)) for i in (1, 2)] == colors[1:], "...the others keep their colours")
    # a full game: five others
    F = make(", ".join(around(a) for a in (60, 100, 180, -100, -60)))
    check(all(F.eval("ON(%d)" % i) for i in range(1, 6)), "five friends: five arrows")
    check(len({tuple(F.eval("COLOR(%d)" % i)) for i in range(1, 6)}) == 5, "...in five colours")
    texts = L.eval("(function() local n = 0; for _, s in ipairs(SLOTS) do if s.child.__name:find('TextBlock') then n = n + 1 end end; return n end)()")
    check(texts == 0, "an arrow and nothing else: no text on the screen")


def lifetimes():
    print("world changes and deaths")
    L = make(around(90))
    check(L.eval("ON()") is True, "shown")
    L.execute("FREE(); for _, f in ipairs(RESETS) do f() end; TICK(2)")
    check(L.eval("ON()") is True and len(list(L.eval("FREED").values())) == 0,
          "another world: built anew, the old widgets not touched (%s)" % list(L.eval("FREED").values()))
    L.execute("FREE(); TICK(3)")
    check(len(list(L.eval("FREED").values())) == 0, "widgets freed without a word: not touched either")
    L.execute("GHOSTS = {}; TICK(40); GHOSTS = { %s }; TICK(130)" % around(90))
    check(L.eval("ON()") is True, "...and the arrow is back within 2 s")
    L.execute("for _, f in ipairs(CLEARED) do f() end; TICK(130)")
    check(L.eval("ON()") is True, "a death took it off the screen: built again")
    # the texture isn't loaded yet
    L = lua54.LuaRuntime()
    L.execute(SETUP, SCRIPTS, tempfile.mkdtemp(prefix="fa-"))
    L.execute("NO_TEX = true; GHOSTS = { %s }; TICK(60)" % around(90))
    check(L.eval("ARROW()") is None, "no arrow texture yet: nothing drawn")
    L.execute("NO_TEX = false; TICK(130)")
    check(L.eval("ON()") is True, "loaded later: the arrow comes")
    # no camera for a moment
    L.execute("CAM = nil; TICK()")
    check(not L.eval("ON()"), "no camera: hidden")
    L.execute("CAM = { X = 0, Y = 0, Z = 0 }; TICK()")
    check(L.eval("ON()") is True, "...back with it")
    bad = [x for x in L.eval("LOG").values() if not str(x).startswith("INFO")]
    check(not bad, "no warnings or errors (%s)" % bad[:3])


def saved():
    print("the switch")
    d = tempfile.mkdtemp(prefix="fa-")
    L = lua54.LuaRuntime()
    L.execute(SETUP, SCRIPTS, d)
    check(L.eval("MS.on('arrow')") is True, "on by default")
    L.execute("MS.toggle('arrow')")
    M = lua54.LuaRuntime()
    M.execute(SETUP, SCRIPTS, d)
    check(M.eval("MS.on('arrow')") is False and M.eval("MS.on('nametags')") is True, "off is remembered on this PC, on its own")


for part in (direction, smooth, in_view, hiding, players, lifetimes, saved):
    part()
print()
print("ALL PASSED" if not fails else "%d FAILED" % len(fails))
sys.exit(1 if fails else 0)
