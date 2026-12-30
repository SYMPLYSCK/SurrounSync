"""The J handbook tabs (mirror/journal_tab.lua) built on stand-in UMG widgets: the REALMS page builds, shows and
hides, fills from the model, and its buttons call the right actions. No game needed; catches Lua errors in the
page code (UMG calls themselves are pcall-wrapped, so only the logic around them is tested).

    PYTHONPATH=tools/testpkg python tools/test-journal-ui.py
"""
import os
import sys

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
local scripts = ...
package.path = scripts .. "\\?.lua;" .. scripts .. "\\mirror\\?.lua;" .. package.path
LOG = {}
local function out(lvl) return function(m) LOG[#LOG + 1] = lvl .. " " .. tostring(m) end end
package.preload["mirror.log"] = function()
    return { info = out("INFO"), warn = out("WARN"), error = out("ERROR"), debug = function() end }
end
local noop = setmetatable({}, { __index = function() return function() end end })
package.preload["mirror.crumb"] = function() return noop end

-- stand-in UObjects: any capitalised field is another stand-in (cached); calling one records the call on its owner
local MT, nid = {}, 0
ALL, PRESSED, HOVER = {}, {}, {}
local function fake(name)
    nid = nid + 1
    local o = setmetatable({ __name = name, __id = nid, props = {}, kids = {} }, MT)
    ALL[#ALL + 1] = o
    return o
end
FAKE = fake
local SPECIAL = {
    IsValid = function() return true end,
    GetAddress = function(o) return o.__id end,
    IsPressed = function(o) return PRESSED[o] == true end,
    -- (IN_CALL: work UE4SS runs inside the next engine call, like a queued ExecuteInGameThread action)
    IsHovered = function(o) local f = IN_CALL; IN_CALL = nil; if f then f() end; return HOVER[o] == true end,
    GetText = function(o) return { ToString = function() return o.typed or "" end } end,
    GetVisibility = function(o) return o.props.SetVisibility and o.props.SetVisibility[1] or 0 end,
    GetChildrenCount = function() return 0 end,
    GetFName = function(o) return { ToString = function() return o.__name end } end,
}
MT.__index = function(o, k)
    if SPECIAL[k] then return SPECIAL[k] end
    if type(k) == "string" and k:match("^[A-Z]") then
        local c = fake(o.__name .. "." .. k)
        c.__method = k
        rawset(o, k, c)
        return c
    end
    return nil
end
MT.__call = function(f, self, ...)
    if type(self) == "table" and getmetatable(self) == MT and f.__method then
        self.props[f.__method] = { ... }
        if f.__method == "SetContent" or f.__method:match("^AddChild") then self.kids[#self.kids + 1] = (...) end
        if f.__method == "AddChildToCanvas" then local sl = fake("ret"); rawset((...), "slot_", sl); return sl end
    end
    return fake("ret")
end
function StaticFindObject(p) return fake(p) end
function StaticConstructObject(cls, outer, name) local o = fake(cls.__name); o.cls = cls.__name; o.wname = name; return o end
function FName(s) return s end
function FText(s) return s end
function NotifyOnNewObject() end

PLAYER = fake("Player")
RESETS = {}
function WORLD_RESET() for _, fn in ipairs(RESETS) do fn() end end
package.preload["mirror.game"] = function()
    return setmetatable({ player = function() return PLAYER end, on_widgets_cleared = function() end, on_world_reset = function(fn) RESETS[#RESETS + 1] = fn end },
        { __index = function() return function() end end })
end

ACTS = {}
local function rec(name) return function(...) ACTS[#ACTS + 1] = { name, ... }; return true end end
local act = setmetatable({}, { __index = function(t, k) local f = rec(k); rawset(t, k, f); return f end })
MODEL = { rows = {}, service = "on", free = true }
COOP = { hosts = {}, requests = {}, guests = {}, chat = {} }
jt = require("mirror.journal_tab")
jt.configure{
    model = function() return COOP end, act = act,
    realms_on = function() return REALMS_ON end,
    realms = function() return MODEL end,
    mods = function() return { rows = {} } end,
    backups = { build = function() return fake("Backups") end, refresh = function() end, handle = function() return false end },
    can_restore = function() return false end,
}
function TICK(n) for _ = 1, n or 1 do jt.tick(0.1) end end
-- the label a button shows (its text block's last SetText)
function LABEL(b)
    local t = b.props.SetContent and b.props.SetContent[1]
    return t and t.props.SetText and t.props.SetText[1]
end
function BUTTON(label, nth)
    local n = 0
    for _, o in ipairs(ALL) do
        if o.cls == "/Script/UMG.Button" and LABEL(o) == label then
            n = n + 1
            if n == (nth or 1) then return o end
        end
    end
end
function WIDGET(cls, prop, value)
    for _, o in ipairs(ALL) do
        if o.cls == "/Script/UMG." .. cls and o.props[prop] and o.props[prop][1] == value then return o end
    end
end
function CLICK(b)
    PRESSED[b] = true; TICK(1)
    PRESSED[b] = nil; HOVER[b] = true; TICK(1); HOVER[b] = nil
end
function LAST_ACT(name) for i = #ACTS, 1, -1 do if ACTS[i][1] == name then return ACTS[i] end end end
function COUNT(name, arg)
    local n = 0
    for _, a in ipairs(ACTS) do if a[1] == name and (arg == nil or a[2] == arg) then n = n + 1 end end
    return n
end
function SHOWN(o) local v = o.props.SetVisibility; return v ~= nil and v[1] ~= 1 end
-- the box new() made under this name (journal_tab names them "SurrounSync_<name>_<n>")
function BOX(name)
    for _, o in ipairs(ALL) do
        if o.wname and o.wname:find("SurrounSync_" .. name .. "_", 1, true) == 1 then return o end
    end
end
-- "green" / "ink" / "other": the colour a text was last given
function COLOR_OF(s)
    for i = #ALL, 1, -1 do
        local o = ALL[i]
        if o.cls == "/Script/UMG.TextBlock" and o.props.SetText and o.props.SetText[1] == s then
            local c = o.props.SetColorAndOpacity and o.props.SetColorAndOpacity[1].SpecifiedColor
            if not c then return nil end
            if c.G > 0.3 and c.R < 0.1 then return "green" end
            if c.R == 0.12 and c.G == 0.08 then return "ink" end
            return "other"
        end
    end
end
function TEXT_SHOWN(s)
    for _, o in ipairs(ALL) do
        if o.cls == "/Script/UMG.TextBlock" and o.props.SetText and o.props.SetText[1] == s then return true end
    end
    return false
end
'''


def make(realms_on):
    L = lua54.LuaRuntime()
    L.execute('REALMS_ON = ' + ("true" if realms_on else "false"))
    L.execute(SETUP, SCRIPTS)
    L.execute('TICK(1)')   # injects into the handbook
    L.execute('PLAYER["JournalOpen?"] = true')
    L.execute('TICK(1)')
    return L


def errors(L):
    return [l for l in L.eval('LOG').values() if l.startswith("WARN") or l.startswith("ERROR")]


def realms_off_keeps_mods():
    print("realms_off_keeps_mods")
    L = make(False)
    check(errors(L) == [], "built without warnings: %s" % errors(L))
    check(L.eval('BUTTON("MODS", 2)') is None, "no MODS tab inside the settings (the only MODS is the ribbon)")
    check(L.eval('WIDGET("CanvasPanel", "SetVisibility", 3)') is None, "no REALMS page")
    check(L.eval('TEXT_SHOWN("MODS")') is True, "the ribbon tab says MODS")


def realms_page():
    print("realms_page")
    L = make(True)
    check(errors(L) == [], "built without warnings: %s" % errors(L))
    check(L.eval('TEXT_SHOWN("REALMS")') is True, "the ribbon tab says REALMS")
    check(L.eval('BUTTON("MODS")') is not None, "MODS moved into the settings")
    L.execute('''MODEL = { service = "on", free = true, rows = {
        { id = "4R5BJRNGWF", name = "Our Farm", info = "Nobody's playing", open = "OPEN" },
        { id = "7K2M9P4Q1Z", name = "A very long Realm name that runs on", info = "LIVE: Ann", open = "JOIN", live = true } } }''')
    # the REALMS ribbon tab is the second tab text ("REALMS") - its button holds that text
    L.execute('for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "REALMS" then TAB = o end end')
    check(L.eval('TAB') is not None, "REALMS tab button found")
    L.execute('CLICK(TAB)')
    check(errors(L) == [], "no errors opening the page: %s" % errors(L))
    check(L.eval('COUNT("realm_list", true)') == 1, "opening asks for a fresh list once")
    # 4 = SelfHitTestInvisible; 3 (HitTestInvisible) took every REALMS button out of hit testing
    check(L.eval('WIDGET("CanvasPanel", "SetVisibility", 4)') is not None, "REALMS canvas shown, its buttons clickable")
    check(L.eval('WIDGET("CanvasPanel", "SetVisibility", 3)') is None, "REALMS canvas never HitTestInvisible")
    L.execute('TICK(6)')
    check(L.eval('TEXT_SHOWN("Our Farm")') is True, "row 1 name")
    check(L.eval('TEXT_SHOWN("A very long Re...")') is True, "long names are cut")
    check(L.eval('BUTTON("JOIN")') is not None, "row 2 says JOIN")
    L.execute('CLICK(BUTTON("OPEN"))')
    a = L.eval('LAST_ACT("realm_open")')
    check(a is not None and a[2] == "4R5BJRNGWF" and a[3] == "OPEN", "OPEN opens that Realm")
    L.execute('CLICK(BUTTON("INVITE", 2))')
    check(L.eval('LAST_ACT("realm_invite")[2]') == "7K2M9P4Q1Z", "INVITE on row 2")
    L.execute('CLICK(BUTTON("KEY", 1))')
    check(L.eval('LAST_ACT("realm_key")[2]') == "4R5BJRNGWF", "KEY on row 1")
    L.execute('WIDGET("EditableText", "SetHintText", "name your Realm").typed = "  My World  "')
    L.execute('CLICK(BUTTON("CREATE"))')
    check(L.eval('LAST_ACT("realm_create")[2]') == "My World", "CREATE with the typed name")
    L.execute('WIDGET("EditableText", "SetHintText", "name your Realm").typed = "   "')
    L.execute('CLICK(BUTTON("CREATE"))')
    check(L.eval('COUNT("realm_create")') == 1, "an empty name does nothing")
    L.execute('WIDGET("EditableText", "SetHintText", "XXXX-XXXX-XXXX-XXXX").typed = "ABCD-EFGH-JKMN-PQRS"')
    L.execute('CLICK(BUTTON("ADD REALM"))')
    check(L.eval('LAST_ACT("realm_add")[2]') == "ABCD-EFGH-JKMN-PQRS", "ADD REALM with the code")
    # in a Realm: the card + member tools, END asks first
    L.execute('''MODEL = { service = "on", free = false, hosting = true, state = "You're hosting.", rows = {},
        current = { id = "4R5BJRNGWF", name = "Our Farm", code = "R-4R5BJ-RNGWF", info = "2 members" } }''')
    L.execute('TICK(6)')
    check(errors(L) == [], "no errors in a Realm: %s" % errors(L))
    check(L.eval('TEXT_SHOWN("YOU\'RE HOSTING")') is True and L.eval('TEXT_SHOWN("MEMBERS")') is True, "card + MEMBERS folder")
    L.execute('CLICK(BUTTON("ADD FRIENDS HERE"))')
    check(L.eval('LAST_ACT("realm_friends")') is not None, "ADD FRIENDS HERE")
    L.execute('CLICK(BUTTON("INVITE CODE"))')
    check(L.eval('LAST_ACT("realm_invite")[2]') == "4R5BJRNGWF", "INVITE CODE for the current Realm")
    # user 2026-10-30 'owner rules': the Realm's rules open from the REALMS page (a Realm has nothing on CO-OP)
    L.execute('''RC = WIDGET("CanvasPanel", "SetVisibility", 4)
        ICONS = {}
        for _, o in ipairs(ALL) do if o.wname and o.wname:find("SurrounSync_IconButton_", 1, true) == 1 then ICONS[#ICONS + 1] = o end end
        GEAR, XB = ICONS[1], ICONS[2]''')
    check(L.eval('SHOWN(BUTTON("RULES"))') is True, "in a Realm: RULES on the card")
    L.execute('CLICK(BUTTON("RULES"))')
    check(L.eval('SHOWN(BOX("Settings"))') is True and L.eval('SHOWN(XB)') is True and L.eval('RC.props.SetVisibility[1]') == 1,
          "RULES opens the settings page, with its X")
    L.execute('CLICK(XB)')
    check(L.eval('SHOWN(BOX("Settings"))') is False and L.eval('RC.props.SetVisibility[1]') == 4,
          "...and its X goes back to the REALMS page, not CO-OP")
    check(errors(L) == [], "no errors through the rules page: %s" % errors(L))
    L.execute('''COOP.realm_session = true
        for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "CO-OP" then CTAB = o end end
        CLICK(CTAB); TICK(6)''')
    check(L.eval('SHOWN(GEAR)') is False, "the CO-OP page has no gear in a Realm")
    L.execute('COOP.realm_session = nil; TICK(6)')
    check(L.eval('SHOWN(GEAR)') is True, "...and has it back outside one")
    L.execute('CLICK(TAB); TICK(6)')
    L.execute('CLICK(BUTTON("END REALM"))')
    check(L.eval('LAST_ACT("realm_end")') is None, "first END press only asks")
    L.execute('TICK(6)')
    check(L.eval('BUTTON("SURE? END IT")') is not None, "END asks SURE?")
    L.execute('CLICK(BUTTON("SURE? END IT"))')
    check(L.eval('LAST_ACT("realm_end")') is not None, "second press ends the Realm")
    # a non-member asking to come in: its own JOIN REQUEST box in the folder with ACCEPT / DECLINE (members are let
    # in by menu.lua). 2026-10-29: the host found no way to let a friend in when it was a relabelled button
    L.execute('MODEL.request = { id = "1002", name = "Bob" }; TICK(6)')
    # (the CO-OP tab's request rows have ACCEPT / DECLINE buttons too, built first; the Realm folder's request box comes
    # next and its TELEPORT box last: the request's are the second-to-last ones)
    L.execute('''local acc, dec = {}, {}
        for _, o in ipairs(ALL) do
            if o.cls == "/Script/UMG.Button" and LABEL(o) == "ACCEPT" then acc[#acc + 1] = o end
            if o.cls == "/Script/UMG.Button" and LABEL(o) == "DECLINE" then dec[#dec + 1] = o end
        end
        RACCEPT, RDECLINE = acc[#acc - 1], dec[#dec - 1]''')
    check(L.eval('TEXT_SHOWN("JOIN REQUEST")') is True and L.eval('TEXT_SHOWN("Bob wants to join Our Farm.")') is True,
          "a join request: JOIN REQUEST, who and where")
    # (the buttons show with their box: they never get a visibility of their own)
    check(L.eval('RACCEPT ~= nil and RDECLINE ~= nil and RACCEPT.props.SetVisibility == nil') is True,
          "...with its own ACCEPT and DECLINE")
    check(L.eval('SHOWN(BOX("RealmRequest"))') is True and L.eval('SHOWN(BOX("RealmBring"))') is False,
          "...BRING FRIENDS makes room for it (chat stays on the page)")
    check(L.eval('BUTTON("ADD FRIENDS HERE")') is not None, "ADD FRIENDS HERE keeps its own job")
    L.execute('CLICK(RACCEPT)')
    a = L.eval('LAST_ACT("accept")')
    check(a is not None and a[2] == "1002" and a[3] == "Bob", "ACCEPT lets that player in")
    check(L.eval('COUNT("realm_friends")') == 1, "...and doesn't run ADD FRIENDS HERE")
    L.execute('CLICK(RDECLINE)')
    check(L.eval('LAST_ACT("decline")') is not None and L.eval('LAST_ACT("decline")[2]') == "1002", "DECLINE turns them away")
    L.execute('MODEL.request = nil; TICK(6)')
    check(L.eval('SHOWN(BOX("RealmRequest"))') is False and L.eval('SHOWN(BOX("RealmBring"))') is True,
          "no request: the box goes, BRING FRIENDS is back")
    # user 2026-10-30: a Realm is fully separate from co-op - its teleports, KICK and VOICE are here, not on CO-OP
    L.execute('''COOP.tp = { who = "Ann", kind = "bring" }; COOP.guests = { { id = "1003", name = "Dee" } }
        COOP.voice_label = "VOICE: ON"; TICK(6)
        TACCEPT, TDECLINE = nil, nil
        for _, o in ipairs(ALL) do
            if o.cls == "/Script/UMG.Button" and LABEL(o) == "ACCEPT" then TACCEPT = o end
            if o.cls == "/Script/UMG.Button" and LABEL(o) == "DECLINE" then TDECLINE = o end
        end''')
    check(L.eval('SHOWN(BOX("RealmTeleport"))') is True and L.eval('TEXT_SHOWN("Ann wants to bring you to them.")') is True
          and L.eval('SHOWN(BOX("RealmBring"))') is False, "a teleport asked for: its own box on the REALMS page")
    L.execute('CLICK(TACCEPT)')
    check(L.eval('LAST_ACT("tp_accept")') is not None, "...ACCEPT takes the teleport")
    L.execute('CLICK(TDECLINE)')
    check(L.eval('LAST_ACT("tp_decline")') is not None, "...DECLINE turns it down")
    check(L.eval('SHOWN(BOX("RealmKickRow"))') is True, "the host's KICK row lists the guests")
    L.execute('CLICK(BUTTON("Dee"))')
    check(L.eval('LAST_ACT("kick")') is None, "first KICK press only asks")
    L.execute('TICK(6); CLICK(BUTTON("SURE?"))')
    k = L.eval('LAST_ACT("kick")')
    check(k is not None and k[2] == "1003", "second press sends that guest off")
    L.execute('CLICK(BUTTON("VOICE: ON"))')
    check(L.eval('LAST_ACT("voice")') is not None, "VOICE on the REALMS page")
    L.execute('COOP.tp, COOP.guests = nil, {}; TICK(6)')
    check(L.eval('SHOWN(BOX("RealmTeleport"))') is False and L.eval('SHOWN(BOX("RealmKickRow"))') is False
          and L.eval('SHOWN(BOX("RealmBring"))') is True, "nothing asked, nobody to kick: those rows go")
    # who's in: one label each, online in green
    L.execute('''MODEL.current.people_list = { { short = "Ann (host)", on = true }, { short = "Bob", on = true },
        { short = "Cy", on = false } }; TICK(6)''')
    check(L.eval('TEXT_SHOWN("Ann (host)")') is True and L.eval('TEXT_SHOWN("Cy")') is True, "members listed one label each")
    check(L.eval('COLOR_OF("Bob")') == "green" and L.eval('COLOR_OF("Cy")') == "ink", "online in green, the others not")
    # a member still waiting for the Realm's host: the card shows it, CANCEL stops asking
    L.execute('''MODEL = { service = "on", free = false, joining = true, state = "Asked Ann to let you in - waiting...", rows = {},
        current = { id = "7K2M9P4Q1Z", name = "Ann's Realm", code = "R-7K2M9-P4Q1Z" } }; TICK(6)''')
    check(L.eval('TEXT_SHOWN("JOINING")') is True, "the card says JOINING")
    L.execute('CLICK(BUTTON("CANCEL"))')
    check(L.eval('LAST_ACT("cancel_join")') is not None, "CANCEL stops asking to join")
    L.execute('MODEL = { service = "on", free = false, armed = true, rows = {}, current = { name = "New" } }; TICK(6)')
    L.execute('CLICK(BUTTON("CANCEL"))')
    check(L.eval('LAST_ACT("realm_cancel")') is not None, "CANCEL while armed")
    check(errors(L) == [], "no errors at the end: %s" % errors(L))


def kick_rows_for_a_full_game():
    """six players: the host can remove any of its five guests, on both pages"""
    print("kick_rows_for_a_full_game")
    five = ", ".join('{ id = "%d", name = "%s" }' % (1002 + i, n) for i, n in
                     enumerate(("Ann", "Bob", "A name of thirty two characters", "Dee", "Eve")))
    L = make(True)
    L.execute("""
        function CELLS()    -- the KICK buttons a player can see: { button, name beside it }
            local out = {}
            for _, o in ipairs(ALL) do
                if o.wname and o.wname:find("SurrounSync_GuestCell_", 1, true) == 1 and SHOWN(o) then
                    for _, row in ipairs(ALL) do
                        if row.wname and row.wname:find("SurrounSync_Guest_", 1, true) == 1 and SHOWN(row) then
                            for _, k in ipairs(row.kids) do
                                if k == o then out[#out + 1] = { b = o.kids[2], name = o.kids[1].props.SetText[1], line = row.wname } end
                            end
                        end
                    end
                end
            end
            return out
        end
        for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "CO-OP" then CTAB = o end end
    """)
    L.execute("if CTAB then CLICK(CTAB) end; COOP.guests = { %s }; COOP.hosting = true; TICK(6)" % five)
    names = [c["name"] for c in L.eval("CELLS()").values()]
    check(names == ["Ann", "Bob", "A name of t.", "Dee", "Eve"], "CO-OP: five guests, each with KICK, long names cut (%s)" % names)
    check(len({c["line"] for c in L.eval("CELLS()").values()}) == 3, "...on three lines")
    L.execute("CLICK(CELLS()[4].b); TICK(6)")
    check(L.eval('LAST_ACT("kick")') is None and L.eval("LABEL(CELLS()[4].b)") == "SURE?", "the first press only asks")
    L.execute("CLICK(CELLS()[4].b)")
    k = L.eval('LAST_ACT("kick")')
    check(k is not None and k[2] == "1005", "the second removes the player shown there (%s)" % (k and k[2]))
    # up to three: one a line, whole names, and each button still means the name beside it
    L.execute("ACTS = {}; table.remove(COOP.guests, 1); table.remove(COOP.guests, 1); TICK(60)")
    cells = list(L.eval("CELLS()").values())
    check([c["name"] for c in cells] == ["A name of thirty two characters", "Dee", "Eve"] and len({c["line"] for c in cells}) == 3,
          "three guests: one a line with their whole names (%s)" % [c["name"] for c in cells])
    L.execute("CLICK(CELLS()[2].b); TICK(6); CLICK(CELLS()[2].b)")
    k = L.eval('LAST_ACT("kick")')
    check(k is not None and k[2] == "1005", "...KICK beside Dee removes Dee (%s)" % (k and k[2]))
    # the REALMS page
    L.execute('''for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "REALMS" then TAB = o end end
        CLICK(TAB); ACTS = {}; COOP.guests = { %s }
        MODEL = { service = "on", free = false, hosting = true, rows = {}, current = { id = "7K2M9P4Q1Z", name = "Our Farm", code = "R-1" } }
        TICK(6)''' % five)
    got = L.eval('(function() local n = 0; for _, s in ipairs({ "Ann", "Bob", "A name.", "Dee", "Eve" }) do local b = BUTTON(s); '
                 'if b and SHOWN(b) then n = n + 1 end end; return n end)()')
    check(got == 5, "REALMS: five guests, a button each (%s)" % got)
    L.execute('CLICK(BUTTON("Eve")); TICK(6); CLICK(BUTTON("SURE?"))')
    k = L.eval('LAST_ACT("kick")')
    check(k is not None and k[2] == "1006", "...the fifth can be removed (%s)" % (k and k[2]))
    # names that start the same (kit 2026-12-29: "Test-g." five times): their ends tell them apart, on both pages
    L.execute("""COOP.guests = {}; for i, n in ipairs({ "Survivor_One", "Survivor_Two", "Zed", "Survivor_with_a_long_name_1", "Survivor_with_a_long_name_2" }) do
        COOP.guests[i] = { id = tostring(1001 + i), name = n } end; TICK(60)""")
    shown = [s for s in ("Sur.One", "Sur.Two", "Zed", "Sur.e_1", "Sur.e_2") if L.eval('BUTTON("%s") ~= nil and SHOWN(BUTTON("%s"))' % (s, s))]
    check(len(shown) == 5, "REALMS: names that start the same are told apart by their ends (%s)" % shown)
    L.execute("CLICK(CTAB); TICK(6)")
    names = [c["name"] for c in L.eval("CELLS()").values()]
    check(names == ["Survivor_One", "Survivor_Two", "Zed", "Survivor.e_1", "Survivor.e_2"], "CO-OP: so are they there (%s)" % names)
    check(errors(L) == [], "no errors: %s" % errors(L))


def realms_paging():
    print("realms_paging")
    L = make(True)
    L.execute('''MODEL = { service = "on", free = true, rows = {
        { id = "1AAAAAAAAA", name = "One", info = "i", open = "OPEN" }, { id = "2AAAAAAAAA", name = "Two", info = "i", open = "OPEN" },
        { id = "3AAAAAAAAA", name = "Three", info = "i", open = "OPEN" }, { id = "4AAAAAAAAA", name = "Four", info = "i", open = "OPEN" } } }''')
    L.execute('for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "REALMS" then TAB = o end end')
    L.execute('CLICK(TAB); TICK(6)')
    check(L.eval('TEXT_SHOWN("1 / 2")') is True, "4 Realms: 2 pages of 3")
    # (the 3rd NEXT: the pad bindings screen's and the MODS tab's are built before it)
    check(L.eval('SHOWN(BUTTON("NEXT >", 3))') is True, "NEXT shown")
    L.execute('CLICK(BUTTON("NEXT >", 3)); TICK(6)')
    check(L.eval('TEXT_SHOWN("2 / 2")') is True and L.eval('TEXT_SHOWN("Four")') is True, "page 2 shows the 4th")
    L.execute('CLICK(BUTTON("OPEN", 1))')
    check(L.eval('LAST_ACT("realm_open")[2]') == "4AAAAAAAAA", "OPEN on page 2 opens the 4th")
    L.execute('MODEL.rows[4] = nil; TICK(6)')
    check(L.eval('TEXT_SHOWN("1 / 1")') is True and L.eval('SHOWN(BUTTON("NEXT >", 3))') is False, "3 Realms: one page, no NEXT")
    check(errors(L) == [], "no errors: %s" % errors(L))


def world_reset_inside_a_call():
    # (live 2026-10-30 13:36:49: a Realm New Game's queued main-menu exit ran inside the tab's IsHovered, the world
    # reset cleared the tab's state, and the same tick indexed it: "journal_tab.lua:1015 attempt to index a nil value")
    print("world_reset_inside_a_call")
    L = make(False)
    check(L.eval('#RESETS') >= 1, "(setup) the tab registered a world reset handler")
    L.execute('IN_CALL = WORLD_RESET')
    ok = L.eval('(pcall(TICK, 1))')
    check(ok is True, "a world reset inside a call made by the tick doesn't break that tick")
    check(L.eval('IN_CALL') is None, "(setup) the reset ran inside the tick")
    ok2 = L.eval('(pcall(TICK, 2))')
    check(ok2 is True and errors(L) == [], "the next ticks build the tab again without errors: %s" % errors(L))


def realms_remove_button():
    # user 2026-10-30: no way to take a Realm off the list - each row's DELETE / LEAVE / REMOVE asks once, then acts
    print("realms_remove_button")
    L = make(True)
    L.execute('''MODEL = { service = "on", free = true, rows = {
        { id = "4R5BJRNGWF", name = "Mine", info = "Nobody's on", open = "OPEN", remove = "DELETE" },
        { id = "7K2M9P4Q1Z", name = "Theirs", info = "LIVE: Ann", open = "JOIN", remove = "LEAVE" },
        { id = "9ABCDEFGHK", name = "Here", info = "x", open = "OPEN", remove = "LEAVE", here = true } } }''')
    L.execute('for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "REALMS" then TAB = o end end')
    L.execute('CLICK(TAB); TICK(6)')
    check(L.eval('BUTTON("DELETE") ~= nil and BUTTON("LEAVE") ~= nil') is True, "owner row DELETE, member row LEAVE")
    check(L.eval('SHOWN(BUTTON("LEAVE", 2))') is False, "not on the Realm I'm in")   # (row 3's: the second LEAVE)
    L.execute('CLICK(BUTTON("DELETE")); TICK(2)')
    check(L.eval('LAST_ACT("realm_remove")') is None and L.eval('TEXT_SHOWN("SURE? DELETE")') is True, "the first press asks")
    L.execute('CLICK(BUTTON("SURE? DELETE")); TICK(2)')
    check(L.eval('LAST_ACT("realm_remove") and LAST_ACT("realm_remove")[2]') == "4R5BJRNGWF", "the second press deletes that Realm")
    L.execute('MODEL.free = false; TICK(6)')
    check(L.eval('SHOWN(BUTTON("LEAVE", 1))') is False, "hidden while in a session")
    check(errors(L) == [], "no errors: %s" % errors(L))


def realms_verify():
    # DBG-20261227-002: VERIFY WITH STEAM by the invite code box; OPEN IN BROWSER and CANCEL only while it waits
    print("realms_verify")
    L = make(True)
    L.execute('''VERIFY = { on = false, calls = {} }
        local function did(x) VERIFY.calls[#VERIFY.calls + 1] = x end
        package.loaded["mirror.realmmembers"] = {
            verifying = function() return VERIFY.on end,
            verify = function() did("verify"); VERIFY.on = true end,
            verify_browser = function() did("browser") end,
            verify_cancel = function() did("cancel"); VERIFY.on = false end }
        MODEL = { service = "on", free = true, rows = {} }''')
    L.execute('for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "REALMS" then TAB = o end end')
    L.execute('CLICK(TAB); TICK(6)')
    shown = lambda: tuple(L.eval('SHOWN(BUTTON("%s"))' % b) for b in ("VERIFY WITH STEAM", "OPEN IN BROWSER"))
    cancel = lambda: L.eval('SHOWN(BUTTON("CANCEL", CN))')
    # (the REALMS card has a CANCEL too: this one is the button next to OPEN IN BROWSER)
    L.execute('''local n = 0
        for _, o in ipairs(ALL) do
            if o.cls == "/Script/UMG.Button" and LABEL(o) == "CANCEL" then
                n = n + 1
                if o.__id > BUTTON("OPEN IN BROWSER").__id and not CN then CN = n end
            end
        end''')
    check(shown() == (True, False) and cancel() is False, "idle: VERIFY WITH STEAM alone %s %s" % (shown(), cancel()))
    check(L.eval('TEXT_SHOWN("Paste an invite code or your Realm key. Lost a Realm on this PC? Sign in through Steam and it comes back.")')
          is True, "one line says what it does")
    L.execute('CLICK(BUTTON("VERIFY WITH STEAM")); TICK(6)')
    check(L.eval('VERIFY.calls[1]') == "verify", "the button starts it")
    check(shown() == (False, True) and cancel() is True, "waiting: OPEN IN BROWSER and CANCEL instead %s %s" % (shown(), cancel()))
    L.execute('CLICK(BUTTON("OPEN IN BROWSER"))')
    check(L.eval('VERIFY.calls[2]') == "browser", "OPEN IN BROWSER")
    L.execute('CLICK(BUTTON("CANCEL", CN)); TICK(6)')
    check(L.eval('VERIFY.calls[3]') == "cancel" and shown() == (True, False) and cancel() is False,
          "CANCEL stops it, the button is back")
    check(L.eval('#VERIFY.calls') == 3 and L.eval('LAST_ACT("cancel_join")') is None and L.eval('LAST_ACT("realm_cancel")') is None,
          "...and no other CANCEL ran")
    L.execute('MODEL.service = nil; TICK(6)')
    check(L.eval('SHOWN(BUTTON("VERIFY WITH STEAM"))') is False, "hidden with no Realm server")
    check(errors(L) == [], "no errors: %s" % errors(L))


def built_when_first_opened():
    # kit 2026-11-11: the build took 47-53 ms and ran three times around one join; it waits for the handbook now
    print("built_when_first_opened")
    L = lua54.LuaRuntime()
    L.execute('REALMS_ON = true')
    L.execute(SETUP, SCRIPTS)
    L.execute('TICK(30)')
    added = lambda: sum(1 for l in L.eval('LOG').values() if "tabs added to the handbook" in l)
    check(added() == 0, "a handbook nobody opened: no tabs built (%d builds in 30 frames)" % added())
    L.execute('PLAYER["JournalOpen?"] = true; TICK(1)')
    check(added() == 1, "opened: built at once, before it shows (%d)" % added())
    L.execute('PLAYER["JournalOpen?"] = false; TICK(5)')
    check(added() == 1, "closed again: kept, not built again (%d)" % added())
    check(errors(L) == [], "no warnings (%s)" % errors(L))


for t in (realms_off_keeps_mods, realms_page, kick_rows_for_a_full_game, realms_paging, world_reset_inside_a_call, realms_remove_button,
          realms_verify, built_when_first_opened):
    t()
print()
print("%d failure(s)" % len(fails))
sys.exit(1 if fails else 0)
