"""Save-safety tests. Runs the mod's real Lua (savefs, backups, slotguard, session) against a temp
SaveGames folder, including simulated crashes and failed file operations.

    pip install --target <dir> lupa, set PYTHONPATH=<dir>, then: python tools/test-saves.py [name-prefix]
"""
import os, shutil, sys, tempfile, time

try:
    from lupa import lua54
except ImportError:
    print("needs lupa (Lua 5.4 for Python): pip install --target <dir> lupa, then set PYTHONPATH=<dir>")
    sys.exit(2)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS = os.path.join(ROOT, "mod", "SurrounSync", "Scripts")
fails = []
TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


def check(cond, what):
    print(("  ok   " if cond else "  FAIL ") + what)
    if not cond:
        fails.append(what)


def LAST_IS(L, verb, arg):
    """The last Realm command sent was `verb arg` (REALM_FAKES' SENT: "realm <seq> <verb> <args>")."""
    last = L.eval('LAST("%s")' % verb)
    return last is not None and last.endswith(" " + verb + " " + arg) and L.eval('SENT[#SENT]') == last


# UE4SS's game-thread loops (util.game_loop): ASYNC() runs the newest loop once and says whether it has stopped.
# No LoopAsync: a poll still posting from LoopAsync's thread (DBG-20261101-008) never runs here.
GAME_LOOPS = ('GLOOPS, GLN = {}, 0; LoopAsync = nil; function ExecuteInGameThread(fn) fn() end; '
              'function LoopInGameThreadWithDelay(ms, fn) GLN = GLN + 1; local h = GLN; GLOOPS[h] = fn; '
              'ASYNC = function() if GLOOPS[h] then fn() end; return GLOOPS[h] == nil end; return h end; '
              'function CancelDelayedAction(h) local had = GLOOPS[h] ~= nil; GLOOPS[h] = nil; return had end')


RUNTIME_LUA = r'''
        local scripts, tmp = ...
        package.path = scripts .. "\\?.lua;" .. scripts .. "\\mirror\\?.lua;" .. package.path
        TMP = tmp
        LOG = {}
        local function out(lvl) return function(m) LOG[#LOG + 1] = lvl .. " " .. tostring(m) end end
        package.preload["mirror.log"] = function()
            return { info = out("INFO"), warn = out("WARN"), error = out("ERROR"), debug = function() end,
                     trace = function() end, configure = function() end }
        end
        function log_has(lvl, pat)
            for _, l in ipairs(LOG) do if l:find("^" .. lvl) and l:find(pat, 1, true) then return true end end
            return false
        end
        REAL = { open = io.open, rename = os.rename, remove = os.remove }
        CALLS = 0
        -- the n-th call of io.open/os.rename/os.remove fails ("fail") or raises ("die"); n = 0: just count
        function inject(n, mode)
            CALLS = 0
            local function wrap(name, real)
                return function(...)
                    CALLS = CALLS + 1
                    if CALLS == n then
                        if mode == "die" then error("CRASH") end
                        return nil, "Permission denied"
                    end
                    return real(...)
                end
            end
            io.open = wrap("open", REAL.open)
            os.rename = wrap("rename", REAL.rename)
            os.remove = wrap("remove", REAL.remove)
        end
        function uninject() io.open, os.rename, os.remove = REAL.open, REAL.rename, REAL.remove end
        savefs = require("mirror.savefs")
        savefs.set_dir_backend(DIRS)
'''


def dir_backend(L):
    def mkdir(p):
        os.makedirs(p, exist_ok=True)
        return True

    def list_dirs(p):
        if not os.path.isdir(p):
            return None
        return L.table_from(sorted(d for d in os.listdir(p) if os.path.isdir(os.path.join(p, d))))

    def rmdir(p):
        shutil.rmtree(p, ignore_errors=True)
        return not os.path.exists(p)

    def rmdir_empty(p):
        try:
            os.rmdir(p)          # fails on a folder with anything in it, like UE's DeleteDirectory(p, false, false)
        except OSError:
            return False
        return True
    return L.table_from({"mkdir": mkdir, "list_dirs": list_dirs, "rmdir": rmdir, "rmdir_empty": rmdir_empty})


def fresh(tmp):
    L = lua54.LuaRuntime(unpack_returned_tuples=True)
    L.globals().DIRS = dir_backend(L)
    L.execute(RUNTIME_LUA, SCRIPTS, tmp)
    return L


def read(p):
    with open(p, "rb") as f:
        return f.read()


def write(p, data):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as f:
        f.write(data)


def leftovers(path):
    return [x for x in (path + ".mirror-new", path + ".mirror-old") if os.path.exists(x)]


@test
def savefs_crc32(L, tmp):
    check(L.eval('savefs.crc32("123456789")') == "cbf43926", "crc32 of the standard check string")
    check(L.eval('savefs.crc32("")') == "00000000", "crc32 of nothing")
    big = bytes(range(256)) * 600
    t = time.time()
    L.globals().BIG = big
    L.eval('savefs.crc32(BIG)')
    ms = (time.time() - t) * 1000
    check(ms < 200, "crc32 of 150 KB in %.0f ms" % ms)


@test
def savefs_write_new_and_overwrite(L, tmp):
    p = os.path.join(tmp, "SaveGames", "S", "Level.sav")
    os.makedirs(os.path.dirname(p))
    ok = L.eval('savefs.write(...)', p, b"one")
    check(ok is True and read(p) == b"one", "write creates a new file")
    ok = L.eval('savefs.write(...)', p, b"two")
    check(ok is True and read(p) == b"two" and not leftovers(p), "overwrite replaces it, no temp files left")


def every_call(L, tmp, body):
    """Run body(L, p) with the n-th file call failing / dying for every n; return list of problems."""
    p = os.path.join(tmp, "SaveGames", "S", "Player.sav")
    os.makedirs(os.path.dirname(p), exist_ok=True)
    write(p, b"OLD")
    L.execute('inject(0)')
    body(L, p)
    total = L.eval('CALLS')
    L.execute('uninject()')
    bad = []
    for mode in ("fail", "die"):
        for n in range(1, total + 1):
            write(p, b"OLD")
            for x in leftovers(p):
                os.remove(x)
            L.execute('inject(...)', n, mode)
            try:
                body(L, p)
            except Exception:
                pass
            L.execute('uninject()')
            if mode == "die":
                L.eval('savefs.repair(...)', p)
            got = read(p) if os.path.exists(p) else None
            if got not in (b"OLD", b"NEW") or (mode == "die" and leftovers(p)):
                bad.append("%s at call %d -> %r %s" % (mode, n, got, leftovers(p)))
    return total, bad


@test
def savefs_crash_at_every_step(L, tmp):
    total, bad = every_call(L, tmp, lambda L, p: L.eval('savefs.write(...)', p, b"NEW"))
    check(total >= 5 and not bad, "write: every failing/dying file call leaves old or new (%d calls) %s" % (total, bad[:3]))


@test
def savefs_fail_returns_false_and_keeps_old(L, tmp):
    p = os.path.join(tmp, "SaveGames", "S", "Player.sav")
    write(p, b"OLD")
    L.execute('inject(0)'); L.eval('savefs.write(...)', p, b"NEW"); total = L.eval('CALLS'); L.execute('uninject()')
    results = []
    for n in range(1, total + 1):
        write(p, b"OLD")
        L.execute('inject(...)', n, "fail")
        ok = L.eval('savefs.write(...)', p, b"NEW")
        L.execute('uninject()')
        ok = ok[0] if isinstance(ok, tuple) else ok
        results.append((ok, read(p)))
    check(all((ok is True and d == b"NEW") or (ok is False and d == b"OLD") for ok, d in results),
          "a failed call returns false with the old file, a true return means the new file")


@test
def savefs_short_write_rejected(L, tmp):
    p = os.path.join(tmp, "SaveGames", "S", "Player.sav")
    write(p, b"OLD")
    L.execute(r'''
        io.open = function(path, mode)
            local f, e = REAL.open(path, mode)
            if not f or not mode:find("w") then return f, e end
            return { write = function(self, d) f:write(d:sub(1, #d // 2)) return self end,
                     close = function() f:close() end }
        end
    ''')
    ok = L.eval('savefs.write(...)', p, b"NEWNEWNEW")
    L.execute('uninject()')
    ok = ok[0] if isinstance(ok, tuple) else ok
    check(ok is False and read(p) == b"OLD" and not leftovers(p), "short write: false, original intact, no temp files")


@test
def savefs_set_is_all_old_or_all_new_after_a_crash(L, tmp):
    """Audit 2026-10-30 F-04: write_set swapped its files in one by one; a crash between two swaps left some files new
    and the rest old, and the per-file repair kept that mix. A set spans folders (a slot's files and its sidecar
    next to the slots), so the repair of any one of its files must finish or undo the whole set."""
    a = os.path.join(tmp, "SaveGames", "S", "Level.sav")
    b = os.path.join(tmp, "SaveGames", "S", "Player.sav")
    c = os.path.join(tmp, "SaveGames", "S_bed_names.txt")
    files = (a, b, c)
    journals = (os.path.join(tmp, "SaveGames", "S", "mirror-saveset.txt"), os.path.join(tmp, "SaveGames", "mirror-saveset.txt"))

    def reset():
        for p in files:
            write(p, b"OLD")
            for x in leftovers(p):
                os.remove(x)
        for j in journals:
            if os.path.exists(j):
                os.remove(j)

    def run():
        return L.eval('savefs.write_set({ { path = select(1, ...), data = "NEW" }, { path = select(2, ...), data = "NEW" }, '
                      '{ path = select(3, ...), data = "NEW" } })', *files)

    reset()
    L.execute('inject(0)'); run(); total = L.eval('CALLS'); L.execute('uninject()')
    bad = []
    for mode in ("fail", "die"):
        for first in (c, a):          # the repair starts in the sidecar's folder or in the slot's
            for n in range(1, total + 1):
                reset()
                L.execute('inject(...)', n, mode)
                try:
                    ok = run()
                except Exception:
                    ok = None
                L.execute('uninject()')
                if mode == "die":
                    for p in (first,) + tuple(x for x in files if x != first):
                        L.eval('savefs.repair(...)', p)
                got = {read(p) if os.path.exists(p) else None for p in files}
                ok = ok[0] if isinstance(ok, tuple) else ok
                left = [x for p in files for x in leftovers(p)] + [j for j in journals if os.path.exists(j)] if mode == "die" else []
                if got not in ({b"OLD"}, {b"NEW"}) or left or (ok is True and got != {b"NEW"}) or (ok is False and got != {b"OLD"}):
                    bad.append("%s at call %d (repair from %s) -> %s %s %s" % (mode, n, os.path.basename(first), sorted(map(str, got)), ok, left))
    check(total >= 10 and not bad, "write_set: every failing/dying file call leaves the whole set old or new (%d calls) %s"
          % (total, bad[:3]))


@test
def savefs_repair_table(L, tmp):
    d = os.path.join(tmp, "SaveGames", "S")
    a = os.path.join(d, "A.sav"); write(a, b"new"); write(a + ".mirror-old", b"old")
    b = os.path.join(d, "B.sav"); write(b + ".mirror-old", b"old")
    c = os.path.join(d, "C.sav"); write(c, b"cur"); write(c + ".mirror-new", b"half")
    for x in (a, b, c):
        L.eval('savefs.repair(...)', x)
    check(read(a) == b"new" and not leftovers(a), "X + old: old removed")
    check(read(b) == b"old" and not leftovers(b), "old only: renamed back to X")
    check(read(c) == b"cur" and not leftovers(c), "new: removed")


@test
def fs_refuses_save_folders(L, tmp):
    p = os.path.join(tmp, "SaveGames", "S", "Level.sav")
    os.makedirs(os.path.dirname(p))
    ok = L.eval('require("mirror.fs").write(...)', p, b"x")
    check(ok is False and not os.path.exists(p) and L.eval('log_has("ERROR", "save folder")'),
          "fs.write refuses a path in SaveGames and logs an error")
    q = os.path.join(tmp, "MirrorBackups", "x.txt")
    os.makedirs(os.path.dirname(q))
    ok = L.eval('require("mirror.fs").copy(...)', p, q)
    check(ok is False, "fs.copy refuses the backup store")
    q2 = os.path.join(tmp, "SurrounSyncBackups", "x.txt")
    os.makedirs(os.path.dirname(q2))
    check(L.eval('require("mirror.fs").write(...)', q2, b"x") is False and not os.path.exists(q2),
          "fs.write refuses the backup store under its new name too")
    r = os.path.join(tmp, "mirror_link_host.txt")
    check(L.eval('require("mirror.fs").write(...)', r, b"ok") is True, "fs.write still works elsewhere")


@test
def savefs_dirs(L, tmp):
    p = os.path.join(tmp, "MirrorBackups", "S", "x y")
    check(L.eval('savefs.mkdir(...)', p) is True and os.path.isdir(p), "mkdir makes the whole tree")
    names = L.eval('savefs.list_dirs(...)', os.path.join(tmp, "MirrorBackups", "S"))
    check(names is not None and list(names.values()) == ["x y"], "list_dirs lists folder names")
    check(L.eval('savefs.rmdir(...)', p) is True and not os.path.exists(p), "rmdir removes it")


@test
def savefs_non_ascii_user_name(L, tmp):
    # report 2026-10-25: user "C:\Users\<cyrillic>" - Lua hands UE ANSI bytes, MakeDirectory fails, no join
    ansi, ue = b"C:\\Users\\\xc0\xf0\\AppData\\Local", "C:\\Users\\Ар\\AppData\\Local".encode("utf-8")
    L.execute('''
        SEEN = {}
        savefs.set_dir_backend{ mkdir = function(p) SEEN[#SEEN + 1] = p; return true end,
            list_dirs = function(p) SEEN[#SEEN + 1] = p; return {} end,
            rmdir = function(p) SEEN[#SEEN + 1] = p; return true end }''')
    L.eval('require("mirror.uepath").set_map(...)', ansi, ue)
    L.eval('savefs.mkdir(...)', ansi + b"\\SurrounDead\\Saved\\SurrounSyncBackups")
    L.eval('savefs.list_dirs(...)', ansi + b"\\SurrounDead\\Saved\\SurrounSyncBackups")
    L.eval('savefs.mkdir(...)', b"C:\\plain\\dir")
    seen = [L.eval('SEEN[%d]' % i) for i in (1, 2, 3)]
    seen = [s if isinstance(s, bytes) else s.encode("utf-8", "surrogateescape") for s in seen]
    check(seen[0] == ue + b"\\SurrounDead\\Saved\\SurrounSyncBackups", "mkdir gets UE's spelling of LOCALAPPDATA")
    check(seen[1] == ue + b"\\SurrounDead\\Saved\\SurrounSyncBackups", "list_dirs gets UE's spelling too")
    check(seen[2] == b"C:\\plain\\dir", "ASCII paths pass through unchanged")
    L.execute('savefs.set_dir_backend{ mkdir = function() return false end }')
    odd = os.path.join(tmp, "\u00c0\u00f0", "b")
    made = L.eval('savefs.mkdir(...)', odd.encode("mbcs"))
    check(made is True and os.path.isdir(odd), "a failing UE mkdir falls back to cmd mkdir for non-ASCII paths")


@test
def localdir_reaches_saves_whatever_the_user_name(L, tmp):
    # a user name the ANSI code page can't spell comes out as "?" - every Lua file call on the saves would fail
    good = os.path.join(tmp, "alias")
    os.makedirs(good)
    af = os.path.join(tmp, "mirror_localdir.txt")
    L.execute('ld = require("mirror.localdir")')
    g = L.globals()
    g.ENV = "C:\\Users\\plain\\AppData\\Local"
    L.execute('ld.configure{ getenv = function() return ENV end, alias_file = "nope.txt" }')
    check(L.eval('ld.get()') == "C:\\Users\\plain\\AppData\\Local\\SurrounDead" and not L.eval('ld.broken()'), "an ASCII path is used as it is")
    g.ENV, g.AF = "C:\\Users\\??\\AppData\\Local", af
    L.execute('ld.configure{ alias_file = AF }')
    check(L.eval('ld.broken()') is True, "a '?' path without an alias is reported broken (Setup FIX makes one)")
    with open(af, "w") as f:
        f.write(good + "\r\n")
    L.execute('ld.configure{}')   # (resets the cache - the 5 s retry in-game)
    check(L.eval('ld.get()') == good and not L.eval('ld.broken()') and L.eval('ld.how()') == "alias",
          "the alias file the bridge/setup writes is used")
    g.ENV = "C:\\Users\\plain2\\AppData\\Local"
    L.execute('ld.configure{}')
    check(L.eval('ld.get()') == "C:\\Users\\plain2\\AppData\\Local\\SurrounDead", "an ASCII path wins over a leftover alias file")
    L.execute('ld.configure{ getenv = os.getenv }')


EMSH = b"EMSH\x01\x00\x00\x00\n\x02\x00\x00"
JPEG = b"\xff\xd8\xff\xe0\x00\x10JFIF"


def saves(tmp, sub="Saved"):
    return os.path.join(tmp, "SurrounDead", sub, "SaveGames")


def broot(tmp, sub="Saved"):
    return os.path.join(tmp, "SurrounDead", sub, "SurrounSyncBackups")


def make_slot(tmp, slot, tag=b"own", sub="Saved", world=True):
    """A stand-in save: EMSH files with distinct bodies, a JPEG thumb, quest + skill sidecars."""
    d = os.path.join(saves(tmp, sub), slot)
    files = {}
    names = (["Level.sav", "General.sav", "Difficulties.sav", "Slot.sav"] if world else []) + ["Player.sav", "PlayerInfo.sav"]
    for n in names:
        files[os.path.join(d, n)] = EMSH + tag + b" " + n.encode() * 50
    if world:
        files[os.path.join(d, "Thumb.sav")] = JPEG + tag
    files[os.path.join(saves(tmp, sub), slot + "_SDQuests.sav")] = EMSH + tag + b" quests"
    files[os.path.join(saves(tmp, sub), slot + "_SkillTree.sav")] = EMSH + tag + b" skills"
    for p, data in files.items():
        write(p, data)
    return files


def configure_backups(L, tmp, sub="Saved", kept=10):
    L.execute('local d, k = ... ; backups = require("mirror.backups"); '
              'backups.configure{ saves_dir = d, kept = k, version = "0.7.0" }', saves(tmp, sub), kept)


def fixed_clock(L, stamp="2026-10-16 15.29.00"):
    L.execute('local s = ... ; local real = os.date; os.date = function(f, t) '
              'if f == "%Y-%m-%d %H.%M.%S" then return s elseif f == "%Y-%m-%d %H:%M:%S" then return (s:gsub("%.", ":")) end '
              'return real(f, t) end', stamp)


def first(r):
    return r[0] if isinstance(r, tuple) else r


def bump(tmp, slot, i, sub="Saved"):
    """the game saved again: a new Slot.sav (else backups.take sees an identical save and skips it)"""
    write(os.path.join(saves(tmp, sub), slot, "Slot.sav"), EMSH + b"save %d" % i)


@test
def backups_old_folder_name_moves(L, tmp):
    """Backups taken under the old name (MirrorBackups) move to SurrounSyncBackups and are still listed."""
    make_slot(tmp, "S1")
    configure_backups(L, tmp)
    folder = take(L, "S1")
    old = os.path.join(tmp, "SurrounDead", "Saved", "MirrorBackups")
    os.rename(broot(tmp), old)
    configure_backups(L, tmp)
    check(os.path.isdir(os.path.join(broot(tmp), "S1", folder)) and not os.path.exists(old),
          "the whole MirrorBackups folder renamed to SurrounSyncBackups")
    check([e["folder"] for e in listing(L, "S1")] == [folder], "...and its backups listed as before")
    make_slot(tmp, "S2")
    os.makedirs(os.path.join(old, "S2", "2026-01-01 00.00.00 before joining"))
    configure_backups(L, tmp)
    check(os.path.isdir(os.path.join(broot(tmp), "S2", "2026-01-01 00.00.00 before joining")),
          "both exist: the old folder's save backups the new one lacks move over")


def take(L, slot, reason="before joining", kind="full", frm=None):
    return first(L.eval('(function(s, r, k, f) return backups.take{ slot = s, reason = r, kind = k, from = f } end)(...)',
                        slot, reason, kind, frm))


def listing(L, slot):
    t = L.eval('require("mirror.backups").list(...)', slot)
    return [dict(e.items()) for e in t.values()] if t else []


def manifest_text(tmp, slot, folder, sub="Saved"):
    return read(os.path.join(broot(tmp, sub), slot, folder, "backup.txt")).decode()


@test
def backups_take_full(L, tmp):
    import re, zlib
    files = make_slot(tmp, "S1")
    configure_backups(L, tmp)
    folder = take(L, "S1")
    check(folder is not None and re.match(r"^\d{4}-\d\d-\d\d \d\d\.\d\d\.\d\d before joining$", folder) is not None,
          "folder named '<date time> before joining' (%s)" % folder)
    bdir = os.path.join(broot(tmp), "S1", folder or "?")
    same = all(os.path.exists(os.path.join(bdir, os.path.basename(p))) and read(os.path.join(bdir, os.path.basename(p))) == data
               for p, data in files.items())
    check(same, "every slot file and both sidecars copied byte-exact, sidecars under their real names")
    m = manifest_text(tmp, "S1", folder) if folder else ""
    lv = files[os.path.join(saves(tmp), "S1", "Level.sav")]
    check("pinned=1" in m and "kind=full" in m and "slot=S1" in m and "version=0.7.0" in m, "manifest header")
    check(("file Level.sav %d %08x\n" % (len(lv), zlib.crc32(lv))) in m, "manifest lists Level.sav with size and CRC32")
    check("file S1_SDQuests.sav " in m and m.split("file S1_SDQuests.sav ")[1].split("\n")[0].endswith(" sidecar"),
          "sidecars marked in the manifest")
    check(os.path.exists(os.path.join(broot(tmp), "README.txt")), "README.txt written")


@test
def backups_retention_and_same_second(L, tmp):
    make_slot(tmp, "S1")
    configure_backups(L, tmp)
    fixed_clock(L)
    names = []
    for i in range(12):
        bump(tmp, "S1", i); names.append(take(L, "S1"))
    check(names[1] == "2026-10-16 15.29.00 before joining (2)", "same second twice -> ' (2)' (%s)" % names[1])
    lst = listing(L, "S1")
    check(len(lst) == 11 and sum(1 for e in lst if e["pinned"]) == 1, "pinned + newest 10 kept (%d)" % len(lst))
    check(len(lst) == 11 and lst[0]["folder"] == names[-1] and lst[-1]["folder"] == names[0], "newest first, the pinned first one last")
    d = os.path.join(broot(tmp), "S1")
    on_disk = [x for x in os.listdir(d) if os.path.isdir(os.path.join(d, x))] if os.path.isdir(d) else []
    check(len(on_disk) == 11 and names[1] not in on_disk, "pruned folders removed from disk")


@test
def backups_orphans_and_verify(L, tmp):
    make_slot(tmp, "S1")
    configure_backups(L, tmp)
    folder = take(L, "S1")
    orphan = os.path.join(broot(tmp), "S1", "2026-01-01 00.00.00 before joining")
    write(os.path.join(orphan, "Level.sav"), b"half")
    check(len(listing(L, "S1")) == 1, "a folder without backup.txt isn't listed")
    L.eval('backups.cleanup_orphans(...)', "S1")
    check(not os.path.exists(orphan), "cleanup_orphans removes it")
    check(first(L.eval('backups.verify(...)', "S1", folder)) is True, "verify passes on an intact backup")
    p = os.path.join(broot(tmp), "S1", folder, "Player.sav")
    data = bytearray(read(p)); data[-1] ^= 1; write(p, bytes(data))
    check(first(L.eval('backups.verify(...)', "S1", folder)) is False, "verify fails after one flipped bit")


@test
def backups_character_from_coop(L, tmp):
    make_slot(tmp, "S1")
    coop = make_slot(tmp, "SurrounSync_Session_1", tag=b"coop")
    configure_backups(L, tmp)
    folder = take(L, "S1", "co-op character not applied", "character", "SurrounSync_Session_1")
    bdir = os.path.join(broot(tmp), "S1", folder or "?")
    got = sorted(os.listdir(bdir)) if os.path.isdir(bdir) else []
    check(got == ["Player.sav", "PlayerInfo.sav", "S1_SDQuests.sav", "S1_SkillTree.sav", "backup.txt"],
          "character backup: player files + sidecars under the OWN save's names (%s)" % got)
    check(got != [] and read(os.path.join(bdir, "S1_SDQuests.sav")) == coop[os.path.join(saves(tmp), "SurrounSync_Session_1_SDQuests.sav")],
          "contents come from the co-op save")
    m = manifest_text(tmp, "S1", folder) if folder else ""
    check("slot=S1" in m and "kind=character" in m, "manifest: slot = own save, kind = character")


@test
def backups_spaces_and_guest_root(L, tmp):
    make_slot(tmp, "My Save 1", sub="Saved_Guest")
    configure_backups(L, tmp, sub="Saved_Guest")
    check(L.eval('backups.root()') == broot(tmp, "Saved_Guest"), "one-PC guest install: backups next to Saved_Guest\\SaveGames")
    folder = take(L, "My Save 1")
    lst = listing(L, "My Save 1")
    check(folder is not None and len(lst) == 1 and first(L.eval('backups.verify(...)', "My Save 1", folder)) is True,
          "a save name with spaces round-trips (take, list, verify)")


def ue_file_backend(L):
    """The engine's file functions (BlueprintFileUtils): UTF-8 paths, whatever the ANSI code page is."""
    def u(p):
        return p.decode("utf-8") if isinstance(p, bytes) else p

    def guard(fn):
        def run(*a):
            try:
                return fn(*[u(x) for x in a]) is not False
            except OSError:
                return False
        return run
    return L.table_from({
        "exists": guard(lambda p: os.path.isfile(p)),
        "dir_exists": guard(lambda p: os.path.isdir(p)),
        "copy": guard(lambda dst, src: shutil.copyfile(src, dst)),
        "move": guard(lambda dst, src: os.replace(src, dst)),
        "delete": guard(lambda p: os.remove(p)),
    })


@test
def backups_save_name_outside_ascii(L, tmp):
    # report 2026-12-08: "no backup of città2 - Luca92 can't join (nothing to back up in città2)", every join. Lua's
    # io/os read a path in the ANSI code page, the save's name comes from the game as UTF-8: such a path goes through
    # the engine's file functions instead (here Python's, which take the UTF-8 name as the game does)
    slot = "città2"
    files = make_slot(tmp, slot)
    L.globals().UEFILES = ue_file_backend(L)
    L.execute('if savefs.set_file_backend then savefs.set_file_backend(UEFILES) end')
    configure_backups(L, tmp)
    r = L.eval('(function(s) return backups.take{ slot = s, reason = "before joining" } end)(...)', slot)
    folder, why = r if isinstance(r, tuple) else (r, None)
    check(folder is not None and why is None, "a save named %s is backed up (%s), not '%s' as in the report"
          % (ascii(slot), folder, why))
    bdir = os.path.join(broot(tmp), slot, folder or "?")
    same = all(os.path.exists(os.path.join(bdir, os.path.basename(p))) and read(os.path.join(bdir, os.path.basename(p))) == data
               for p, data in files.items())
    check(same, "every file and both sidecars copied byte-exact")
    check(first(L.eval('backups.verify(...)', slot, folder or "?")) is True, "...and the copy verifies")
    p = os.path.join(saves(tmp), slot, "Player.sav")
    ok = first(L.eval('savefs.write(...)', p, b"new player"))
    check(ok is True and read(p) == b"new player", "a write into that save lands in it (%s)" % ok)
    check(not any(n.endswith((".mirror-new", ".mirror-old")) for n in os.listdir(os.path.dirname(p))),
          "...with no temp copies left beside it")
    check(L.eval('savefs.exists(...)', p) is True and L.eval('savefs.exists(...)', p + "x") is False, "exists tells which is there")
    check(L.eval('savefs.dir_exists(...)', os.path.dirname(p)) is True, "the save's folder is found")
    check(L.eval('savefs.remove(...)', p) is True and not os.path.exists(p), "remove takes the file away")
    # Sentinel R3: a sidecar sits in the ASCII SaveGames folder, where io.open(.., "wb") on the UTF-8 name made a
    # garbled file instead of failing, and the real sidecar was moved aside and deleted - write and write_set both
    side = os.path.join(saves(tmp), slot + "_SDQuests.sav")
    ok = first(L.eval('savefs.write(...)', side, b"quests 2"))
    check(ok is True and read(side) == b"quests 2", "a write of the save's quest sidecar lands in it (%s)" % ok)
    ok = first(L.eval('(function(p, q) return savefs.write_set{ { path = p, data = "quests 3" }, '
                      '{ path = q, data = "player 3" } } end)(...)', side, p))
    check(ok is True and read(side) == b"quests 3" and read(p) == b"player 3",
          "a set of the sidecar + a file in the save lands whole (%s)" % ok)
    odd = sorted(n for n in os.listdir(saves(tmp)) if n.startswith("citt") and not n.startswith(slot))
    check(not odd, "no garbled names beside the save (%s)" % [ascii(n) for n in odd])
    check(not [n for n in os.listdir(saves(tmp)) if n.endswith((".mirror-new", ".mirror-old", "mirror-saveset.txt"))],
          "no temp copies or journal left in SaveGames")
    left = [n for n in os.listdir(os.environ.get("TEMP", ".")) if n.startswith("SurrounSync_io_")]
    check(not left, "no scratch files left in TEMP (%s)" % left)


@test
def backups_failing_file_call(L, tmp):
    make_slot(tmp, "S1")
    configure_backups(L, tmp)
    fixed_clock(L)
    L.execute('inject(0)'); take(L, "S1"); total = L.eval('CALLS'); L.execute('uninject()')
    shutil.rmtree(os.path.join(broot(tmp), "S1"), ignore_errors=True)
    bad = []
    for n in range(1, total + 1):
        L.execute('inject(...)', n, "fail")
        folder = take(L, "S1")
        L.execute('uninject()')
        lst = listing(L, "S1")
        ok_backup = folder is not None and len(lst) == 1 and first(L.eval('backups.verify(...)', "S1", folder)) is True
        none = folder is None and len(lst) == 0
        if not (ok_backup or none):
            bad.append("call %d: folder=%s listed=%d" % (n, folder, len(lst)))
        shutil.rmtree(os.path.join(broot(tmp), "S1"), ignore_errors=True)
    check(total > 10 and not bad, "a failing file call -> a complete, verified backup or none (%d calls) %s" % (total, bad[:3]))


@test
def backups_lost_index_is_rebuilt(L, tmp):
    make_slot(tmp, "S1")
    configure_backups(L, tmp)
    fixed_clock(L)
    a = take(L, "S1"); bump(tmp, "S1", 1); b = take(L, "S1")
    os.remove(os.path.join(broot(tmp), "S1", "index.txt"))
    bump(tmp, "S1", 2); c = take(L, "S1")
    lst = listing(L, "S1")
    check([e["folder"] for e in lst] == [c, b, a] and lst[-1]["pinned"] and not lst[0]["pinned"],
          "a lost index.txt is rebuilt from the manifests: old backups stay listed, the first stays pinned")
    L.eval('backups.cleanup_orphans(...)', "S1")
    check(all(os.path.isdir(os.path.join(broot(tmp), "S1", x)) for x in (a, b, c)), "cleanup never removes a complete backup")


@test
def backups_restore_request(L, tmp):
    make_slot(tmp, "S1")
    configure_backups(L, tmp)
    folder = take(L, "S1")
    L.eval('backups.request_restore(...)', "S1", folder)
    r = L.eval('backups.pending_restore()')
    check(r is not None and r["slot"] == "S1" and r["folder"] == folder, "pending_restore returns the request")
    L.eval('backups.cancel_restore()')
    check(L.eval('backups.pending_restore()') is None, "cancel removes it")


COOP = "SurrounSync_Session_1"


def guard(L, tmp, sub="Saved"):
    configure_backups(L, tmp, sub)
    L.execute('local d = ... ; slotguard = require("mirror.slotguard"); '
              'slotguard.configure{ saves_dir = d, coop_base = "SurrounSync_Session", legacy_base = "MirrorCoop_Session" }', saves(tmp, sub))
    os.makedirs(os.path.join(saves(tmp, sub), COOP), exist_ok=True)


def world_files(tag=b"host"):
    return {"Level.sav": EMSH + tag + b" level" * 40, "General.sav": EMSH + tag + b" general",
            "Difficulties.sav": EMSH + tag + b" diff", "Slot.sav": EMSH + tag + b" slot", "Thumb.sav": JPEG + tag * 8}


def lua_files(L, files):
    t = L.table()
    for k, v in files.items():
        t[k] = v
    return t


def log_write(L, **kw):
    L.eval('slotguard.log_write(...)', L.table_from(kw))


def snapshot(tmp, slot, sub="Saved"):
    """every file of a save (folder + sidecars) -> bytes"""
    out = {}
    d = os.path.join(saves(tmp, sub), slot)
    if os.path.isdir(d):
        for n in os.listdir(d):
            if os.path.isfile(os.path.join(d, n)):
                out[n] = read(os.path.join(d, n))
    for x in ("_SDQuests.sav", "_SkillTree.sav", "_Quests.sav"):
        p = os.path.join(saves(tmp, sub), slot + x)
        if os.path.exists(p):
            out[x] = read(p)
    return out


@test
def guard_drops_only_an_empty_new_save(L, tmp):
    # a guest's Save menu "new save" in co-op: the game wrote only Thumb.sav there, the save went to the co-op slot
    guard(L, tmp)
    d = saves(tmp, "Saved")
    write(os.path.join(d, "NewSave", "Thumb.sav"), JPEG + b"thumb")
    check(first(L.eval('slotguard.drop_stray("NewSave")')) is True and not os.path.exists(os.path.join(d, "NewSave")),
          "a thumbnail-only new save is removed (it showed in the load list and couldn't load)")
    make_slot(tmp, "S1")
    before = snapshot(tmp, "S1")
    check(L.eval('slotguard.relist_due') is True, "...and the game's save list is to be read again")
    L.execute('slotguard.relist_due = false')
    check(not first(L.eval('slotguard.drop_stray("S1")')) and snapshot(tmp, "S1") == before, "a real save is never touched")
    write(os.path.join(d, COOP, "Thumb.sav"), JPEG)
    check(not first(L.eval('slotguard.drop_stray(...)', COOP)) and os.path.exists(os.path.join(d, COOP, "Thumb.sav")),
          "a co-op save is refused")
    write(os.path.join(d, "Odd", "Thumb.sav"), JPEG)
    write(os.path.join(d, "Odd", "notes.txt"), b"mine")
    check(not first(L.eval('slotguard.drop_stray("Odd")')) and os.path.exists(os.path.join(d, "Odd", "notes.txt")),
          "a folder with anything else in it stays")
    check(not first(L.eval('slotguard.drop_stray("../x")')), "a path is refused")
    check(L.eval('slotguard.relist_due') is False, "nothing removed: no re-read asked for")


@test
def guard_names(L, tmp):
    guard(L, tmp)
    make_slot(tmp, "S1")
    bad = [n for n in ("", "..", "a/b", "a\\b", "C:x", "x*", "a..b") if L.eval('slotguard.valid_name(...)', n)]
    check(not bad, "names with .. / \\ : * are invalid %s" % bad)
    check(L.eval('slotguard.is_coop(...)', COOP) and not L.eval('slotguard.is_coop("S1")'), "is_coop")
    check(L.eval('slotguard.is_own("S1")') and not L.eval('slotguard.is_own(...)', COOP)
          and not L.eval('slotguard.is_own("Nope")'), "is_own: a real save with Player.sav, never a co-op save")


@test
def guard_validate_world(L, tmp):
    guard(L, tmp)
    ready = {"nonce": "17", "expect_nonce": "17", "slot": "QuickSave1_Host", "count": 5}

    def ok(files, **over):
        r = dict(ready); r.update(over)
        return first(L.eval('slotguard.validate_world(...)', lua_files(L, files), L.table_from(r))) is True
    good = world_files()
    check(ok(good), "a normal host world passes")
    f = dict(good); f["Evil.sav"] = EMSH + b"x" * 20
    check(not ok(f), "unknown file name rejected")
    f = dict(good); del f["Level.sav"]
    check(not ok(f, count=4), "missing Level.sav rejected")
    f = dict(good); f["Level.sav"] = b"GVAS" + b"x" * 40
    check(not ok(f), "Level.sav without the EMSH header rejected")
    f = dict(good); f["Thumb.sav"] = EMSH + b"x" * 20
    check(not ok(f), "Thumb.sav that isn't a JPEG rejected")
    f = dict(good); f["Level.sav"] = EMSH + b"x" * (17 * 1024 * 1024)
    check(not ok(f), "17 MB file rejected")
    check(not ok(good, nonce="16"), "wrong nonce rejected")
    check(not ok(good, count=6), "file count 6 rejected")
    check(not ok(good, slot="..\\x"), "host slot name with .. rejected")


@test
def guard_refusal_reason_reaches_caller(L, tmp):
    guard(L, tmp)
    r = L.eval('slotguard.import_world(...)', "SurrounSync_Session_2", lua_files(L, world_files()))
    check(isinstance(r, tuple) and r[0] is None and "co-op save" in (r[1] or ""), "a refusal returns nil plus the reason (%s)" % (r,))


@test
def structure_only_guard_uses_savefs(L, tmp):
    import re
    mods = os.path.join(SCRIPTS, "mirror")
    users = sorted(f[:-4] for f in os.listdir(mods) if f.endswith(".lua")
                   and re.search(r'require\("mirror\.savefs"\)', open(os.path.join(mods, f), encoding="utf-8").read()))
    # (realm: atomic writes in its own SurrounSyncRealms folder only; Realm saves go through slotguard)
    check(users == ["backups", "devtest", "realm", "slotguard"],
          "only backups, slotguard, realm (and devtest's probe) require savefs: %s" % users)
    realm_src = open(os.path.join(mods, "realm.lua"), encoding="utf-8").read()
    check("SaveGames" not in realm_src and "saves_dir" not in realm_src, "realm.lua never names a save folder")


@test
def guard_refusals(L, tmp):
    guard(L, tmp)
    make_slot(tmp, "S1")
    before = snapshot(tmp, "S1")
    log_write(L, step="building", own="S1", coop=COOP)
    r = L.eval('slotguard.import_world(...)', "S1", lua_files(L, world_files()))
    check(first(r) is None and snapshot(tmp, "S1") == before and L.eval('log_has("ERROR", "slotguard: refused")'),
          "world files into an own save: refused, logged, nothing written")
    os.makedirs(os.path.join(saves(tmp), "SurrounSync_Session_2"))
    check(first(L.eval('slotguard.import_world(...)', "SurrounSync_Session_2", lua_files(L, world_files()))) is None,
          "import into a co-op save that isn't the session log's: refused")
    L.eval('slotguard.purge("S1")')
    check(snapshot(tmp, "S1") == before, "purge of an own save: refused")
    check(first(L.eval('slotguard.copy_character_home(...)', COOP, "..\\S1")) is None, "names with .. refused")
    make_slot(tmp, COOP, tag=b"coop", world=False)
    log_write(L, step="leaving", own="Nope", coop=COOP)
    os.makedirs(os.path.join(saves(tmp), "Nope"))
    check(first(L.eval('slotguard.copy_character_home(...)', COOP, "Nope")) is None, "copy home into a save without Player.sav: refused")


@test
def guard_foreign_coop_named_save(L, tmp):
    """A save the PLAYER named like a co-op slot (no SurrounSync marker, no session log) is never emptied or reused."""
    guard(L, tmp)
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"players")
    before = snapshot(tmp, COOP)
    check(L.eval('slotguard.foreign(...)', COOP) is True, "co-op-named folder with an unmarked save: foreign")
    L.eval('slotguard.purge(...)', COOP)
    check(snapshot(tmp, COOP) == before, "purge of a foreign co-op-named save: refused, nothing deleted")
    check(first(L.eval('slotguard.seed_character(...)', "S1", COOP)) is None and snapshot(tmp, COOP) == before,
          "building a co-op session into it: refused, nothing written")
    check(L.eval('slotguard.is_coop("SurrounSync_Session_x2")') is False and L.eval('slotguard.is_coop("SurrounSync_Session_12")') is True
          and L.eval('slotguard.is_coop("SurrounSync_Session")') is True and L.eval('slotguard.is_coop("SurrounSync_Sessions")') is False,
          "co-op names: only <base> or <base>_<number>")
    os.makedirs(os.path.join(saves(tmp), "SurrounSync_Session_2"))
    L.eval('slotguard.seed_character(...)', "S1", "SurrounSync_Session_2")
    check(L.eval('slotguard.foreign("SurrounSync_Session_2")') is False, "a co-op save the mod built: not foreign")
    L.eval('slotguard.purge("SurrounSync_Session_2")')
    check(os.listdir(os.path.join(saves(tmp), "SurrounSync_Session_2")) == [], "...emptied, marker included")


@test
def guard_copy_home_fingerprint(L, tmp):
    guard(L, tmp)
    make_slot(tmp, "S1")
    coop = make_slot(tmp, COOP, tag=b"coop")
    own_world = {k: v for k, v in snapshot(tmp, "S1").items() if k in ("Level.sav", "General.sav", "Difficulties.sav", "Slot.sav", "Thumb.sav")}
    stamp = L.eval('slotguard.stamp("S1")')
    log_write(L, step="leaving", own="S1", coop=COOP, own_stamp=stamp)
    r = first(L.eval('slotguard.copy_character_home(...)', COOP, "S1"))
    after = snapshot(tmp, "S1")
    cs = snapshot(tmp, COOP)
    check(r == "copied", "matching fingerprint -> copied (%s)" % r)
    check(all(after[k] == cs[k] for k in ("Player.sav", "PlayerInfo.sav", "_SDQuests.sav", "_SkillTree.sav")),
          "player files and sidecars now come from the co-op save")
    check(all(after[k] == v for k, v in own_world.items()), "own world files byte-identical (never the host's)")
    check(any(e["reason"] == "before going home" for e in listing(L, "S1")), "a 'before going home' backup was taken first")

    make_slot(tmp, "S2")
    write(os.path.join(saves(tmp), "S2", "Slot.sav"), EMSH + b"original")
    log_write(L, step="leaving", own="S2", coop=COOP, own_stamp=L.eval('slotguard.stamp("S2")'))
    write(os.path.join(saves(tmp), "S2", "Slot.sav"), EMSH + b"saved later")
    before = snapshot(tmp, "S2")
    r = first(L.eval('slotguard.copy_character_home(...)', COOP, "S2"))
    kept = [e for e in listing(L, "S2") if e["reason"] == "co-op character not applied"]
    check(r == "kept" and snapshot(tmp, "S2") == before and len(kept) == 1 and kept[0]["kind"] == "character",
          "changed fingerprint -> 'kept': own save untouched, co-op character stored as a character backup")


@test
def guard_failing_backup_blocks_copy(L, tmp):
    guard(L, tmp)
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"coop")
    log_write(L, step="leaving", own="S1", coop=COOP, own_stamp=L.eval('slotguard.stamp("S1")'))
    before = snapshot(tmp, "S1")
    L.execute('backups.take = function() return nil, "disk full" end')
    r = L.eval('slotguard.copy_character_home(...)', COOP, "S1")
    check(first(r) is None and snapshot(tmp, "S1") == before, "no backup -> no copy, own save untouched")


@test
def guard_log_formats(L, tmp):
    guard(L, tmp)
    m = os.path.join(saves(tmp), "mirror_coop_session.txt")
    write(m, b"own=S1\ncoop=MirrorCoop_Session_3\nhome=1.0 2.0 3.0 4.0\nphase=leaving\n")
    t = L.eval('slotguard.log_read()')
    t = first(t)
    check(t is not None and t["step"] == "home" and t["own"] == "S1" and t["coop"] == "MirrorCoop_Session_3"
          and t["own_stamp"] is None, "0.6.0 marker with phase=leaving -> step home")
    write(m, b"own=S1\ncoop=MirrorCoop_Session_3\n")
    check(first(L.eval('slotguard.log_read()'))["step"] == "joined", "0.6.0 marker without phase -> step joined")
    write(m, b"\x00\x01garbage")
    r = L.eval('slotguard.log_read()')
    check(isinstance(r, tuple) and r[0] is None and r[1] == "bad", "garbage -> nil, 'bad'")
    L.eval('slotguard.log_quarantine()')
    check(not os.path.exists(m) and os.path.exists(m + ".mirror-bad"), "quarantine renames it to .mirror-bad")
    log_write(L, step="joined", own="S1", coop=COOP, home="1 2 3 4", own_stamp="abcd0123", host="Host Name", version="0.7.0")
    t = first(L.eval('slotguard.log_read()'))
    check(t["step"] == "joined" and t["host"] == "Host Name" and t["own_stamp"] == "abcd0123", "new format round-trips")
    L.eval('slotguard.log_clear()')
    check(L.eval('slotguard.log_read()') is None, "log_clear removes it")


@test
def guard_apply_restore(L, tmp):
    guard(L, tmp)
    files = make_slot(tmp, "S1")
    folder = take(L, "S1")
    write(os.path.join(saves(tmp), "S1", "Player.sav"), EMSH + b"broken later")
    write(os.path.join(saves(tmp), "S1_SDQuests.sav"), EMSH + b"broken later")
    r = first(L.eval('slotguard.apply_restore(...)', "S1", folder))
    now = snapshot(tmp, "S1")
    check(r is True and now["Player.sav"] == files[os.path.join(saves(tmp), "S1", "Player.sav")]
          and now["_SDQuests.sav"] == files[os.path.join(saves(tmp), "S1_SDQuests.sav")], "restore puts every file back")
    check(any(e["reason"] == "before restore" for e in listing(L, "S1")), "the state before the restore was backed up")
    p = os.path.join(broot(tmp), "S1", folder, "Level.sav")
    data = bytearray(read(p)); data[-1] ^= 1; write(p, bytes(data))
    check(first(L.eval('slotguard.apply_restore(...)', "S1", folder)) is None, "a corrupt backup is refused")
    log_write(L, step="joined", own="S1", coop=COOP)
    check(first(L.eval('slotguard.apply_restore(...)', "S1", folder)) is None, "no restore while a co-op session is open")


SESSION_FAKES = r'''
local saves, own = ...
CURRENT, SAVING, SAVES, LOADS, NOTES = own, 0, 0, {}, {}
BLOBS_IN, BLOBS_OUT, FILES_IN, FILES_OUT = {}, {}, {}, {}
-- (the map FNames: CurrentLevel is the map the game opened last, Event_LoadLevel's argument the one it loads)
function FName(s) return { ToString = function() return s end } end
LEVEL, LOADED_MAPS, IN_RANGE = FName("LongdownValley"), {}, false
local function obj(t)
    t.IsValid = t.IsValid or function() return true end
    t.GetAddress = t.GetAddress or function() return t.addr or 1 end
    return t
end
-- (util.class_name valid-checks the class: a fake class needs IsValid too)
local function cls(name) return function() return obj{ GetFName = function() return { ToString = function() return name end } end } end end
-- the game saving into the current slot, the way EMS does: Slot.sav (save time) + the player files change
function GAME_SAVE()
    SAVES, SAVING = SAVES + 1, 2
    local d = saves .. "\\" .. CURRENT
    for _, n in ipairs({ "Slot.sav", "Player.sav", "PlayerInfo.sav" }) do
        local f = REAL.open(d .. "\\" .. n, "wb")
        if f then f:write("EMSH " .. n .. " of " .. CURRENT .. " save " .. SAVES); f:close() end
    end
end
PLAYER = obj{ addr = 7, BP_JigMultiplayer = {},
    K2_GetActorLocation = function() return { X = 1, Y = 2, Z = 3 } end,
    K2_GetActorRotation = function() return { Pitch = 0, Yaw = 10, Roll = 0 } end,
    K2_TeleportTo = function() return true end, ClearUI = function() end, DestroyActors = function() end,
    Event_LoadPlayer = function() end }
PC = obj{ SaveGameToSlot = function() GAME_SAVE() end }
WORLD = obj{}
local function exists_dir(n) local f = REAL.open(saves .. "\\" .. n .. "\\.p", "wb"); if f then f:close(); REAL.remove(saves .. "\\" .. n .. "\\.p"); return true end return false end
EMSLIB = obj{
    IsSavingOrLoading = function() return SAVING > 0 end,
    SetCurrentSaveGameName = function(_, _, s) CURRENT = s end,
    DoesSaveSlotExist = function(_, _, n) return exists_dir(n) end,
    GetSortedSaveSlots = function() return {} end,
    GetNamedSlotInfo = function() error("no") end,
    GetSlotInfoSaveGame = function() error("no") end,
}
EMSOBJ = setmetatable(obj{ GetClass = cls("EMSObject"), CachedCustomSaves = { ForEach = function() end } },
    { __index = function(_, k) if k == "CurrentSaveGameName" then return CURRENT end end })
GI = obj{ GetClass = cls("SD_GameInstance_C"), Event_LoadLevel = function(_, l)
    LOADS[#LOADS + 1] = CURRENT
    LOADED_MAPS[#LOADED_MAPS + 1] = type(l) == "table" and l.ToString and l:ToString() or tostring(l)
end }
GI.CurrentLevel = LEVEL
function StaticFindObject(p) if p:find("EMSFunctionLibrary", 1, true) then return EMSLIB end end
function FindAllOf(c) if c == "EMSObject" then return { EMSOBJ } end return {} end
function FindFirstOf(c) if c == "SD_GameInstance_C" then return GI end end
ModifierKey = { CONTROL = 1 }
TICKS, NEW_PLAYER = {}, {}
package.loaded["mirror.game"] = {
    player = function() return PLAYER end, controller = function() return PC end, world = function() return WORLD end,
    on_tick = function(fn) TICKS[#TICKS + 1] = fn end, on_ready = function(fn) end,
    player_hook = function() end, keybind = function() end,
    on_new_player = function(fn) NEW_PLAYER[#NEW_PLAYER + 1] = fn end,
    in_shooting_range = function() return IN_RANGE end,
}
package.loaded["mirror.link"] = {
    kind = function() return "file" end,
    put_blob = function(n, t) BLOBS_OUT[n] = t end, get_blob = function(n) return BLOBS_IN[n] end,
    reset_blob = function(n) BLOBS_IN[n] = nil end,
    put_file = function(n, d, tag) FILES_OUT[n] = { d, tag } end,
    get_file = function(n) local x = FILES_IN[n]; if x then return x[1], x[2] end end,
    peer_name = function() return "Host" end, peer_age = function() return 0 end,
}
package.loaded["mirror.ghost"] = { exists = function() return false end, destroy = function() end,
    location = function() return nil end, is = function() return false end, get = function() return nil end }
LOGGED_NOTES = 0   -- (notify.show logs every message not passed quiet)
package.loaded["mirror.notify"] = { show = function(m, _, _, _, o) NOTES[#NOTES + 1] = m
    if not (o and o.quiet) then LOGGED_NOTES = LOGGED_NOTES + 1 end end, clear = function() end }
ASKS = {}
package.loaded["mirror.names"] = { ask = function(o) ASKS[#ASKS + 1] = o; return true end,
    asking = function() return false end }
package.loaded["mirror.invdiag"] = { snapshot = function() end, live_containers = function() return 3 end }
package.loaded["mirror.jig"] = { contents_of = function() return {} end }
CFG = { diagnostics = false,
    phase2 = { coop_slot = "SurrounSync_Session", legacy_coop_slot = "MirrorCoop_Session", coop_slots = 8, saved_override = "Saved", saved_dir = {},
               teleport_settle = 3.0, teleport_tolerance = 2000 },
    save = { backups_kept = 10, checkpoints = true, checkpoint_delay = 5.0, checkpoint_min_interval = 20.0,
             host_gone_countdown = 30, peer_gone_after = 15, file_link_gone_after = 45, guest_gone_reset = 30 } }
session = require("mirror.session")
-- (animgate's tick runs first each frame, as main.lua registers it first: mod saves wait 2 frames for it)
function TICK(n, dt)
    for _ = 1, n or 1 do
        require("mirror.util").new_frame()   -- one game frame each, like game.lua
        require("mirror.animgate").tick()
        session.tick(dt or 0.5)
        if SAVING > 0 then SAVING = SAVING - 1 end
    end
end
function note_has(s) for _, m in ipairs(NOTES) do if m:find(s, 1, true) then return true end end return false end
'''


def session_rt(L, tmp, own="S1"):
    for i in range(1, 9):
        os.makedirs(os.path.join(saves(tmp), "SurrounSync_Session_%d" % i), exist_ok=True)
    L.execute(SESSION_FAKES, saves(tmp), own)


def host_answers(L, files=None, count=None, slot="QuickSave1_Host"):
    """Play the host: answer the guest's join request with these world files."""
    req = L.eval('BLOBS_OUT["req"]') or ""
    nonce = req.split(" ")[1] if " " in req else "0"
    files = world_files() if files is None else files
    for n, d in files.items():
        L.eval('(function(n, d, t) FILES_IN["world_" .. n] = { d, t } end)(...)', n, d, nonce)
    L.eval('(function(s) BLOBS_IN["world"] = s end)(...)', "ready %s %s %d" % (nonce, slot, count or len(files)))


def joined_session(L, tmp):
    """own save S1, join the host, return (own files before, host world)"""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    before = snapshot(tmp, "S1")
    host_answers(L)
    L.execute('TICK(4)')
    return before


@test
def session_join_builds_coop_save(L, tmp):
    before = joined_session(L, tmp)
    coop = snapshot(tmp, COOP)
    hw = world_files()
    check(L.eval('session.state()') == "joined", "joined (%s)" % L.eval('session.state()'))
    check(all(coop.get(k) == v for k, v in hw.items()), "co-op save holds the host's world files")
    check(coop.get("Player.sav") == before["Player.sav"] and coop.get("_SDQuests.sav") == before["_SDQuests.sav"],
          "co-op save holds the guest's own character + sidecars")
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    check(t is not None and t["step"] == "joined" and t["own"] == "S1" and t["coop"] == COOP and t["own_stamp"],
          "session log: step joined with own, coop and the own fingerprint")
    check(any(e["reason"] == "before joining" for e in listing(L, "S1")), "own save backed up before joining")
    check(L.eval('LOADS[#LOADS]') == COOP, "the co-op save was loaded")


# the game's save starts and never ends (EMS's IsSavingOrLoading stays true)
STUCK_SAVE = 'local g = GAME_SAVE; GAME_SAVE = function() g(); SAVING = 1000000 end; '


@test
def session_stuck_save_gives_up_the_join(L, tmp):
    """The game never finishes saving (IsSavingOrLoading stays true): the join gives up instead of 'One moment, please'
    to every key press until the game is restarted (audit 2026-11-10)."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute(STUCK_SAVE + 'session.request_toggle()')
    L.execute('TICK(30)')
    check(L.eval('session.state()') == "saving_own", "15 s of saving: still waiting (%s)" % L.eval('session.state()'))
    L.execute('TICK(40)')
    check(L.eval('session.state()') == "idle", "35 s of saving: the join gave up (%s)" % L.eval('session.state()'))
    check(L.eval('BLOBS_OUT["req"]') is None, "...no join request went out")
    check(L.eval('note_has("still saving")'), "...and the player is told why")


@test
def session_stuck_save_keeps_the_player_in_coop(L, tmp):
    """Leaving while the game never finishes saving: stay in co-op (copying a half-written save home could lose the
    character) and say so, so Leave can be tried again (audit 2026-11-10)."""
    before = joined_session(L, tmp)
    L.execute(STUCK_SAVE + 'session.request_toggle()')
    L.execute('TICK(70)')
    check(L.eval('session.state()') == "joined", "35 s of saving at Leave: still in co-op, Leave works again (%s)" % L.eval('session.state()'))
    check(L.eval('note_has("still saving")'), "...and the player is told why")
    check(snapshot(tmp, "S1") == before, "own save untouched")


def requested_session(L, tmp):
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    check(L.eval('session.state()') == "requested", "(setup) join requested (%s)" % L.eval('session.state()'))


@test
def session_request_ends_when_the_hosts_game_closes(L, tmp):
    """Waiting for the host's world while its game closes: stop waiting after a few seconds, not after 120 (audit 2026-11-10)."""
    requested_session(L, tmp)
    L.execute('PS = "gone"; session.set_peer_state(function() return PS end)')
    L.execute('TICK(4)')
    check(L.eval('session.state()') == "requested", "2 s of 'gone' (a blip): still waiting")
    L.execute('TICK(8)')
    check(L.eval('session.state()') == "idle", "6 s of 'gone': stopped waiting (%s)" % L.eval('session.state()'))
    check(L.eval('note_has("closed before sending")'), "...and the player is told why")
    host_answers(L)
    L.execute('TICK(4)')
    check(L.eval('session.state()') == "idle" and L.eval('#LOADS') == 0, "a world that arrives afterwards loads nothing")


@test
def session_request_ends_at_the_hosts_goodbye(L, tmp):
    """The host stops hosting (its goodbye) while the guest waits for its world: the wait ends there (audit 2026-11-10)."""
    requested_session(L, tmp)
    check(L.eval('session.host_stopped()') is True, "the goodbye ends the wait")
    check(L.eval('session.state()') == "idle", "...back to idle (%s)" % L.eval('session.state()'))
    check(L.eval('session.host_stopped()') is False, "...and is nothing to a guest not waiting")


@test
def session_failed_level_load_is_retried_then_told(L, tmp):
    """The level load errors after the player's world was torn down (actors destroyed): tried again, and if it keeps
    failing the player is told what to do instead of standing in a broken world marked joined (audit 2026-11-10)."""
    requested_session(L, tmp)
    L.execute('TRIES, FAIL_N = 0, 1; local real = GI.Event_LoadLevel; '
              'GI.Event_LoadLevel = function(...) TRIES = TRIES + 1; if TRIES <= FAIL_N then error("no level") end return real(...) end')
    host_answers(L)
    L.execute('TICK(80)')
    check(L.eval('TRIES') == 2 and L.eval('LOADS[#LOADS]') == COOP, "one failed load: tried again, the co-op save loaded (%s tries)" % L.eval('TRIES'))
    check(not L.eval('note_has("Restart the game")'), "...without a warning")

    L2 = fresh(tmp)
    requested_session(L2, tmp)
    L2.execute('TRIES = 0; GI.Event_LoadLevel = function() TRIES = TRIES + 1; error("no level") end')
    host_answers(L2)
    L2.execute('TICK(120)')
    check(L2.eval('TRIES') == 3, "a load that keeps failing: three tries (%s)" % L2.eval('TRIES'))
    check(L2.eval('note_has("Restart the game")'), "...then the player is told to restart (the trip is finished at start-up)")


@test
def session_join_without_a_spot_to_go_to_still_finishes(L, tmp):
    """Loaded into the host's world, nowhere to teleport to (no host position, no ghost: the fakes give none): the join
    finishes in place after a while instead of staying 'joining' for good (audit 2026-11-10)."""
    joined_session(L, tmp)
    L.execute('TICK(20)')
    check(L.eval('session.in_world()') is False, "10 s in: still trying to place the player")
    L.execute('TICK(50)')
    check(L.eval('session.in_world()') is True, "35 s in: the join finished without the teleport")
    check(L.eval('note_has("couldn\'t place you next to")'), "...and says so")


@test
def session_join_pressed_at_home_keeps_the_link(L, tmp):
    """Join pressed again right after coming home: the menu's 'home, disconnect' (home_since) must not end the link
    the new join is about to use, in the frame between the press and the session reading it (audit 2026-11-10)."""
    joined_session(L, tmp)
    L.execute('session.request_toggle(); TICK(80)')
    check(L.eval('session.state()') == "idle" and L.eval('session.home_since()') is not None,
          "(setup) home after leaving (%s, home_since %s)" % (L.eval('session.state()'), L.eval('session.home_since()')))
    L.execute('session.request_toggle()')
    check(L.eval('session.home_since()') is None, "a join waiting to start: not 'home' for the menu, the link stays")


@test
def session_firewall_save_menu_while_joined(L, tmp):
    """The game's Save menu / new-slot autosave while joined points EMS at another slot: the save goes to the co-op save."""
    before = joined_session(L, tmp)
    os.makedirs(os.path.join(saves(tmp), "MenuSlot"))
    L.execute('CURRENT = "MenuSlot"; require("mirror.save_guard").run_before_save(); PC:SaveGameToSlot()')
    check(L.eval('CURRENT') == COOP, "save pointed back at the co-op save (%s)" % L.eval('CURRENT'))
    check(os.listdir(os.path.join(saves(tmp), "MenuSlot")) == [], "nothing written into the slot the menu picked")
    check(snapshot(tmp, "S1") == before, "own save untouched")
    L.execute('TICK(4)')
    check(L.eval('session.state()') == "joined", "still in co-op (the save isn't taken for leaving)")


@test
def session_firewall_coop_slot_outside_session(L, tmp):
    """Not in a session, EMS pointed at a co-op save: the save goes to the slot the world was loaded from."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('for _, fn in ipairs(NEW_PLAYER) do fn() end')
    L.execute('CURRENT = "%s"; require("mirror.save_guard").run_before_save()' % COOP)
    check(L.eval('CURRENT') == "S1", "save sent back to the world's own save (%s)" % L.eval('CURRENT'))


def stray_rt(L, tmp, coop_files=True):
    """report 2026-10-26: own save S1, but the game's current save (Continue) is a leftover co-op slot"""
    make_slot(tmp, "S1")
    if coop_files:
        make_slot(tmp, COOP, tag=b"coop")
    session_rt(L, tmp, own=COOP)
    L.execute('EMSLIB.GetSortedSaveSlots = function() return { "%s", "S1" } end' % COOP)


def run_ticks(L, n=12):
    L.execute('for _ = 1, %d do require("mirror.util").new_frame(); require("mirror.animgate").tick(); '
              'for _, fn in ipairs(TICKS) do fn(0.5) end; session.tick(0.5) end' % n)


@test
def stray_startup_points_continue_at_own_save(L, tmp):
    stray_rt(L, tmp, coop_files=False)
    L.execute('local p = PLAYER; PLAYER = nil; session.preinit(CFG); PLAYER = p')  # mod start: no world yet
    check(L.eval('CURRENT') == "S1", "startup: Continue no longer loads the co-op slot (%s)" % L.eval('CURRENT'))
    L.execute('CURRENT = "S1"; session.preinit(CFG)')
    check(L.eval('CURRENT') == "S1", "an own save stays the current save")


@test
def stray_startup_without_any_own_save_points_at_a_free_name(L, tmp):
    """report 2026-10-28: no own save at all (new player / saves deleted) - Continue stayed on the co-op slot, New Game
    saved into it, and Realms / hosting said 'leftover co-op save' for every new world"""
    session_rt(L, tmp, own=COOP)
    L.execute('EMSLIB.GetSortedSaveSlots = function() return { "%s" } end' % COOP)
    L.execute('local p = PLAYER; PLAYER = nil; session.preinit(CFG); PLAYER = p')
    check(L.eval('CURRENT') == "SaveSlot", "startup: the current save is a fresh own name (%s)" % L.eval('CURRENT'))
    os.makedirs(os.path.join(saves(tmp, "Saved"), "SaveSlot"))   # a folder the game left, no Player.sav
    L.execute('CURRENT = "%s"; local p = PLAYER; PLAYER = nil; session.preinit(CFG); PLAYER = p' % COOP)
    check(L.eval('CURRENT') == "SaveSlot2", "a name whose folder exists is never used (%s)" % L.eval('CURRENT'))


@test
def stray_startup_leaves_an_open_session_alone(L, tmp):
    stray_rt(L, tmp, coop_files=False)
    guard(L, tmp)
    L.eval('slotguard.log_write(...)', L.table_from({"step": "joined", "own": "S1", "coop": COOP}))
    L.execute('slotguard.log_quarantine()')
    L.execute('session.preinit(CFG)')
    check(L.eval('CURRENT') == COOP, "a kept session log: the current save isn't moved")


@test
def stray_join_saves_nothing_and_offers_own_save(L, tmp):
    stray_rt(L, tmp)
    before = snapshot(tmp, COOP)
    L.execute('session.init(CFG, "guest", function() return true end)')
    # (startup already fixed Continue - this player got in anyway, e.g. picked the slot in Load Game)
    L.execute('CURRENT = "%s"; for _, fn in ipairs(NEW_PLAYER) do fn() end' % COOP)
    L.execute('session.request_toggle()')
    run_ticks(L)
    check(L.eval('SAVES') == 0 and snapshot(tmp, COOP) == before, "no save into the co-op slot before refusing")
    check(L.eval('session.state()') == "idle" and L.eval('BLOBS_OUT["req"]') is None, "no join from the co-op slot")
    check(L.eval('#ASKS') >= 1, "the player is offered their own save")


@test
def stray_world_offers_one_click_load(L, tmp):
    stray_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    # (startup already fixed Continue - this player got in anyway, e.g. picked the slot in Load Game)
    L.execute('CURRENT = "%s"; for _, fn in ipairs(NEW_PLAYER) do fn() end' % COOP)
    check(L.eval('session.stray_coop()') is True, "the loaded world is a leftover co-op save")
    run_ticks(L)
    check(L.eval('#ASKS') == 1, "one offer (not one per tick): %d" % L.eval('#ASKS'))
    L.execute('ASKS[1].done()')
    run_ticks(L, 2)
    check(L.eval('LOADS[#LOADS]') == "S1", "the button loads the player's own save (%s)" % L.eval('LOADS[#LOADS]'))


@test
def saves_run_from_the_engines_timer_not_inside_lua(L, tmp):
    # player reports 2026-10-30 12:23 + 12:42: a host's game froze in SaveGameToSlot called from our Lua (a Realm
    # leave, a join right after the Realm loaded). UE4SS holds its Lua lock for the whole call; a save that waits on
    # loading threads, which take that lock to build objects, never returns (DBG-20261027-006 family). The engine's
    # timer runs the game's own save one frame later with no Lua call open.
    stray_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('''
        TIMERS = {}
        KSL = { IsValid = function() return true end,
                K2_SetTimer = function(_, o, f, t, loop) TIMERS[#TIMERS + 1] = { o = o, f = f, t = t, loop = loop } end }
        local sfo = StaticFindObject
        function StaticFindObject(p) if p:find("KismetSystemLibrary", 1, true) then return KSL end return sfo(p) end
        n0 = SAVES
        session.save_now()
        T0 = #TIMERS
        function FRAMES(n) for i = 1, n do require("mirror.util").new_frame(); require("mirror.animgate").tick() end end
        FRAMES(1); T1 = #TIMERS
        FRAMES(2)
    ''')
    check(L.eval('SAVES') == L.eval('n0'), "no save inside the Lua call")
    # (the save's hook destroys the ghost at once: the timer waits until animation runs on the game thread)
    check(L.eval('T0') == 0 and L.eval('T1') == 0, "no timer before animation is on the game thread")
    check(L.eval('#TIMERS') == 1 and L.eval('TIMERS[1].o == PC') and L.eval('TIMERS[1].f') == "SaveGameToSlot"
          and L.eval('TIMERS[1].loop') is False, "the game's own SaveGameToSlot is put on the engine's timer, once")
    check(L.eval('session.saving()') is True, "a save asked for counts as saving until it runs (a join exports after it)")
    L.execute('PC[TIMERS[1].f](PC)')
    check(L.eval('SAVES') == L.eval('n0') + 1, "the timer's call saves")
    L.execute('SAVING = 0; REAL_CLOCK = os.clock; CLK = REAL_CLOCK(); os.clock = function() return CLK end')
    L.execute('TIMERS = {}; n2 = SAVES; session.save_now(); CLK = CLK + 0.5')
    check(L.eval('session.saving()') is True and L.eval('SAVES') == L.eval('n2'), "0.5 s: still waiting for the engine")
    L.execute('CLK = CLK + 0.6; session.saving(); SAVING = 0; CLK = CLK + 5; session.saving()')
    check(L.eval('SAVES') == L.eval('n2') + 1, "never started: one direct save after 1 s, no more (%d)" % (L.eval('SAVES') - L.eval('n2')))
    L.execute('n3 = SAVES; session.save_now(); SAVING = 1; session.saving(); SAVING = 0; CLK = CLK + 5; session.saving()')
    check(L.eval('SAVES') == L.eval('n3'), "the save system busy = the asked save started: no fallback save on top")
    L.execute('os.clock = REAL_CLOCK')
    L.execute('KSL.K2_SetTimer = function() error("no timer") end; n1 = SAVES; session.save_now(); FRAMES(3)')
    check(L.eval('SAVES') == L.eval('n1') + 1, "no timer to be had: saved at once, as before")


@test
def a_second_links_session_copy_sees_the_save_start(L, tmp):
    # DBG-20261030-003 (report 20261031-010520, host + 2 guests): the [to2] copy of the session asked for a save at
    # every join request / checkpoint and 1 s later saved AGAIN ("the engine's timer didn't start the save within
    # 1 s - saving now") although the save had run: the save-start hook was only set up by the firewall, which a
    # link's copy doesn't install. Every copy watches the saves it asks for.
    stray_rt(L, tmp)
    L.execute('''
        package.loaded["mirror.link"].tags = function() return { out = "to2" } end
        HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = pre; return true end
        session.init(CFG, "host", function() return true end)
        for _, fn in ipairs(TICKS) do fn(2.5) end
        KSL = { IsValid = function() return true end, K2_SetTimer = function() end }
        local sfo = StaticFindObject
        function StaticFindObject(p) if p:find("KismetSystemLibrary", 1, true) then return KSL end return sfo(p) end
        n0 = SAVES
        session.save_now()
        for i = 1, 3 do require("mirror.util").new_frame(); require("mirror.animgate").tick() end
        -- the engine's timer runs the game's save; our hook on it comes first
        HOOKED = HOOKS["/Game/Blueprints/BP_PlayerController.BP_PlayerController_C:SaveGameToSlot"]
        if HOOKED then HOOKED() end
        PC:SaveGameToSlot()
        SAVING = 0
        REAL_CLOCK = os.clock; CLK = REAL_CLOCK() + 2; os.clock = function() return CLK end
        for _, fn in ipairs(TICKS) do fn(0.5) end
        session.saving()
        os.clock = REAL_CLOCK
    ''')
    check(L.eval('HOOKED ~= nil'), "a link's copy of the session hooks the save itself")
    check(L.eval('SAVES') == L.eval('n0') + 1,
          "...and sees it start: one save, no second one 1 s later (%d)" % (L.eval('SAVES') - L.eval('n0')))


@test
def own_world_settings_come_back_before_any_save(L, tmp):
    # T11 item 2 (Sentinel R2): back home after co-op, the own world settings are set before a save writes the
    # world's Difficulties.sav - the mod's own save and one the game starts itself (sleeping), through the save hook
    stray_rt(L, tmp)
    L.execute('''
        RESTORES = 0
        require("mirror.worldset").restore_now = function() RESTORES = RESTORES + 1; return true end
        HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = pre; return true end
        session.init(CFG, "guest", function() return true end)
        for _, fn in ipairs(TICKS) do fn(2.5) end
        session.save_now()
        n_mine = RESTORES
        HOOKED = HOOKS["/Game/Blueprints/BP_PlayerController.BP_PlayerController_C:SaveGameToSlot"]
        if HOOKED then HOOKED() end
    ''')
    check(L.eval('n_mine') == 1, "the mod's save asks for the restore first (%d)" % L.eval('n_mine'))
    check(L.eval('HOOKED ~= nil') and L.eval('RESTORES') == 2, "...and so does any save the game starts (%d)" % L.eval('RESTORES'))


@test
def stray_offer_comes_once_per_save(L, tmp):
    # report 0.13.2 21:20-21:41: a player who stayed in the leftover save got the offer again on every respawn (5x)
    stray_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('CURRENT = "%s"; for _, fn in ipairs(NEW_PLAYER) do fn() end' % COOP)
    run_ticks(L)
    check(L.eval('#ASKS') == 1, "offered once")
    L.execute('for _, fn in ipairs(NEW_PLAYER) do fn() end')   # respawn: the same save loads again, offer ignored
    run_ticks(L)
    check(L.eval('#ASKS') == 1, "not asked again for the same save after a reload (%d)" % L.eval('#ASKS'))
    L.execute('ASKS[1].done()')
    run_ticks(L, 2)
    check(L.eval('LOADS[#LOADS]') == "S1", "the first offer's button still loads the own save")


@test
def stray_main_menu_load_fixes_continue_only_there(L, tmp):
    # the save system may not exist at mod start: the main menu's map load is the second chance
    stray_rt(L, tmp, coop_files=False)
    L.execute('MAP_HOOKS = {}; function RegisterLoadMapPostHook(fn) MAP_HOOKS[#MAP_HOOKS + 1] = fn end')
    L.execute('session.preinit(CFG); for _, fn in ipairs(NEW_PLAYER) do fn() end')
    check(L.eval('#MAP_HOOKS') == 1, "one map-load hook")
    L.execute('local function world(n) return { get = function() return { GetFullName = function() return n end } end } end '
              'WORLD_AT = world')
    L.execute('CURRENT = "%s"; MAP_HOOKS[1](nil, WORLD_AT("World /Game/Levels/LongdownValley.LongdownValley"))' % COOP)
    check(L.eval('CURRENT') == COOP, "a loaded world: its current save is never re-pointed (its saves would hit S1)")
    L.execute('MAP_HOOKS[1](nil, WORLD_AT("World /Game/Levels/MainMenu.MainMenu"))')
    check(L.eval('CURRENT') == "S1", "main menu: Continue points at the own save again (%s)" % L.eval('CURRENT'))


@test
def i18n_messages(L, tmp):
    L.execute('i18n = require("mirror.i18n")')
    check(L.eval('i18n.t("load_own_first")') == "Load one of your own saves first, then join.", "English by default")
    check(L.eval('i18n.set("ru")') is True and L.eval('i18n.t("peer_older", "Akiyame")').startswith("У Akiyame"),
          "Russian with the friend's name")
    check(L.eval('i18n.set("xx")') is False and L.eval('i18n.lang()') == "en", "an unknown language is refused")
    check(L.eval('i18n.t("stray_msg", "50% off")').find("50% off") > 0, "a % in a name doesn't break the text")
    keys = set(L.eval('(function() local k = {} for n in pairs(i18n.LANGS.en) do k[#k + 1] = n end return table.concat(k, " ") end)()').split())
    for lang in ("ru", "de", "es", "fr", "pt"):
        got = set(L.eval('(function(l) local k = {} for n in pairs(i18n.LANGS[l]) do k[#k + 1] = n end return table.concat(k, " ") end)(...)', lang).split())
        check(got == keys, "%s has every message" % lang)
        for k in keys:
            n_en = L.eval('select(2, i18n.LANGS.en[...]:gsub("%%%%s", ""))', k)
            n_l = L.eval('(function(l, k) return select(2, i18n.LANGS[l][k]:gsub("%%%%s", "")) end)(...)', lang, k)
            if n_en != n_l:
                check(False, "%s.%s has %d %%s, English %d" % (lang, k, n_l, n_en))


@test
def stray_not_in_a_real_session(L, tmp):
    joined_session(L, tmp)
    L.execute('for _, fn in ipairs(NEW_PLAYER) do fn() end')
    run_ticks(L)
    check(L.eval('session.stray_coop()') is False and L.eval('#ASKS') == 0, "joined: the co-op world is no stray")


@test
def session_leave_copies_character_home(L, tmp):
    before = joined_session(L, tmp)
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    own = snapshot(tmp, "S1")
    check(own["Player.sav"].startswith(b"EMSH Player.sav of " + COOP.encode()), "own save got the co-op character")
    check(all(own[k] == before[k] for k in ("Level.sav", "General.sav", "Difficulties.sav", "Thumb.sav")),
          "own world files untouched (never the host's)")
    check(not os.path.exists(os.path.join(saves(tmp), COOP, "Level.sav")), "co-op save emptied after going home")
    check(L.eval('LOADS[#LOADS]') == "S1" and L.eval('session.state()') == "idle", "own save loaded, idle")
    check(any(e["reason"] in ("before going home", "before joining") for e in listing(L, "S1")),
          "own save backed up before the copy (unchanged since joining: the 'before joining' copy is that backup)")


@test
def session_leave_clears_own_cached_player_before_home_load(L, tmp):
    # DBG-20261027-007: the home load reads EMS's cached PlayerInfo, not the copied file - the own slot's
    # entry still held the pre-join inventory, so co-op takes were lost and put-ins came home again
    joined_session(L, tmp)
    L.execute('''
        local function save(name) return { name = name, IsValid = function() return true end } end
        local entries = { { k = "PlayerInfo@cso@S1", o = save("own") }, { k = "PlayerInfo@cso@''' + COOP + '''", o = save("coop") },
                          { k = "General@cso@S1", o = save("general") } }
        EMSOBJ.CachedCustomSaves = { ForEach = function(_, fn)
            for _, e in ipairs(entries) do fn(e.k, { get = function() return e.o end }) end
        end }
        RESETS = {}
        EMSLIB.ResetCustomSave = function(_, _, obj, kind) RESETS[#RESETS + 1] = { name = obj.name, kind = kind, loads = #LOADS } end''')
    loads0 = L.eval('#LOADS')
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    check(L.eval('LOADS[#LOADS]') == "S1", "went home")
    check(L.eval('#RESETS') == 1 and L.eval('RESETS[1].name') == "own" and L.eval('RESETS[1].kind') == 1,
          "only the own slot's cached PlayerInfo is cleared (ClearMemory) (%s)" % L.eval('#RESETS'))
    check(L.eval('RESETS[1].loads') == loads0, "cleared before the home load")
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")).startswith(b"EMSH Player.sav of " + COOP.encode()),
          "the file the load will read is the co-op character")


HOME_BED = "1 100.0 200.0 300.0 0.000000 0.000000 0.000000 1.000000"
HOST_BED = "1 5000.0 6000.0 700.0 0.000000 0.000000 0.000000 1.000000"
WORLD_BED = "1 8000.0 9000.0 100.0 0.000000 0.000000 0.000000 1.000000"


def bed_session(L, tmp):
    """own save S1 with a bed at home; joined, arrived (teleport done) and the host-world bed applied"""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('PC.RespawnPointEnabled = true; PC.RespawnLoc = { Translation = { X = 100, Y = 200, Z = 300 }, '
              'Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.set_peer_locator(function() return { X = 0, Y = 0, Z = 0 } end)')
    join_and_arrive(L)


def join_and_arrive(L):
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    L.eval('(function(s) BLOBS_IN["hostbed"] = s end)(...)', HOST_BED)
    host_answers(L)
    L.execute('TICK(30)')


def bed_now(L): return L.eval('require("mirror.beds").read()')


def beds_file(tmp):
    p = os.path.join(os.path.dirname(saves(tmp)), "mirror_coop_beds.txt")
    return read(p).decode() if os.path.exists(p) else ""


@test
def session_respawn_points(L, tmp):
    bed_session(L, tmp)
    check(L.eval('session.in_world()'), "joined and arrived")
    check(bed_now(L) == HOST_BED, "no bed of my own in this world yet: the host's bed (%s)" % bed_now(L))
    check(("home|S1=" + HOME_BED) in beds_file(tmp), "home bed noted until it's back at home")
    L.execute('PC.RespawnLoc = { Translation = { X = 8000, Y = 9000, Z = 100 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    L.execute('TICK(6)')
    check(("world|Host|QuickSave1_Host|S1=" + WORLD_BED) in beds_file(tmp), "a bed set in the host's world is remembered")
    L.execute('session.request_toggle()')
    L.execute('TICK(1)')
    check(bed_now(L) == HOME_BED, "the leave save carries the home bed (%s)" % bed_now(L))
    L.execute('TICK(30)')
    check(L.eval('session.state()') == "idle" and "home|S1" not in beds_file(tmp), "home: nothing left to restore")
    check(bed_now(L) == HOME_BED, "home bed on the character at home")
    join_and_arrive(L)
    check(L.eval('session.in_world()') and bed_now(L) == WORLD_BED, "rejoin: the bed I set there (%s)" % bed_now(L))


@test
def session_bed_set_just_before_leaving_is_remembered(L, tmp):
    # 2026-11-10: a new respawn point was only read every 2 s - set one and press Leave at once, and it was lost
    bed_session(L, tmp)
    L.execute('PC.RespawnLoc = { Translation = { X = 8000, Y = 9000, Z = 100 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    # (one 10 ms frame: the Leave key is handled there, the 2 s read doesn't come round)
    L.execute('session.request_toggle(); TICK(1, 0.01)')
    check(("world|Host|QuickSave1_Host|S1=" + WORLD_BED) in beds_file(tmp),
          "the bed set right before Leave is remembered for the next visit (%s)" % beds_file(tmp).replace("\n", " "))
    check(bed_now(L) == HOME_BED, "the leave save still carries the home bed (%s)" % bed_now(L))


@test
def realm_bed_stays_whoever_hosts(L, tmp):
    # 2026-11-10: a Realm's beds were kept under the host's name - another member hosting, the Realm character's own
    # respawn point was replaced by that host's bed (or a random start)
    realm_guest_session(L, tmp, realm_character(b"member"), home_bed=True)
    L.execute('session.set_peer_locator(function() return { X = 0, Y = 0, Z = 0 } end)')
    L.eval('(function(s) BLOBS_IN["hostbed"] = s end)(...)', HOST_BED)
    # (the load brought the Realm character's PlayerInfo, its respawn point with it)
    L.execute('PC.RespawnPointEnabled = true; PC.RespawnLoc = { Translation = { X = 8000, Y = 9000, Z = 100 }, '
              'Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    L.execute('TICK(40)')
    check(L.eval('session.state()') == "joined" and bed_now(L) == WORLD_BED,
          "the Realm character keeps the bed it set here, not the host's (%s)" % bed_now(L))
    realm_bed = "1 300.0 400.0 50.0 0.000000 0.000000 0.000000 1.000000"
    L.execute('PC.RespawnLoc = { Translation = { X = 300, Y = 400, Z = 50 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    L.execute('TICK(6)')
    check(("realm|" + REALM + "=" + realm_bed) in beds_file(tmp),
          "a bed set in the Realm is kept under the Realm, not its host (%s)" % beds_file(tmp).replace("\n", " "))
    # Sentinel R6: the Leave save is the stored Realm character - with the home bed put on before it, every later
    # visit loaded the home world's spot as "the Realm character's bed"
    L.execute('session.request_toggle(); TICK(1, 0.01)')
    check(bed_now(L) == realm_bed, "the Realm's Leave save keeps the Realm bed, not the home one (%s)" % bed_now(L))
    # (home: the own save isn't written by a Realm visit - realm_guest_plays_realm_character - so its own respawn
    # point comes back with it)


@test
def session_respawn_point_after_menu_exit(L, tmp):
    bed_session(L, tmp)
    check(bed_now(L) == HOST_BED, "host's bed while joined")
    L.execute('CURRENT = "S1"; session.on_load_level()')
    L.execute('TICK(30)')
    check(L.eval('session.state()') == "idle" and bed_now(L) == HOME_BED, "home bed back after a menu exit (%s)" % bed_now(L))
    check("home|S1" not in beds_file(tmp), "restored: no longer pending")


MENU_LOAD = ('HOOKS["/Game/Blueprints/SD_GameInstance.SD_GameInstance_C:Event_LoadLevel"](nil, '
             '{ get = function() return { ToString = function() return "MainMenu" end } end })')
MENU_LOADED = 'MAP_HOOKS[1](nil, { get = function() return { GetFullName = function() return "World /Game/Levels/MainMenu.MainMenu" end } end })'


def menu_session(L, tmp):
    """joined, with the Event_LoadLevel and map-load hooks captured"""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('MAP_HOOKS = {}; function RegisterLoadMapPostHook(fn) MAP_HOOKS[#MAP_HOOKS + 1] = fn end; '
              'HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = pre; return true end')
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('for _, fn in ipairs(TICKS) do fn(0.5) end')   # (the firewall's tick hooks Event_LoadLevel)
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    before = snapshot(tmp, "S1")
    host_answers(L)
    L.execute('TICK(4)')
    check(L.eval('session.state()') == "joined", "joined (%s)" % L.eval('session.state()'))
    return before


@test
def session_main_menu_while_joined_goes_home(L, tmp):
    """DBG-20261030-004: the pause menu's MAIN MENU while joined left the guest 'joined' at the menu. Now the co-op
    character goes home once the menu is there and no save runs, and Continue points at the own save."""
    menu_session(L, tmp)
    L.execute('GAME_SAVE()')   # the game saves the co-op world on its way to the menu
    coop_player = read(os.path.join(saves(tmp), COOP, "Player.sav"))
    L.execute('SAVING = 6; ' + MENU_LOAD)
    L.execute(MENU_LOADED)
    L.execute('TICK(1)')
    check(L.eval('session.state()') == "joined", "waits while the game still saves")
    L.execute('TICK(8)')
    check(L.eval('session.state()') == "idle", "left the session at the main menu (%s)" % L.eval('session.state()'))
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")) == coop_player, "co-op character copied into the own save")
    check(L.eval('require("mirror.slotguard").log_read()') is None, "session log closed")
    check(not os.path.exists(os.path.join(saves(tmp), COOP, "Player.sav")), "co-op save purged")
    check(L.eval('CURRENT') == "S1", "Continue points at the own save (%s)" % L.eval('CURRENT'))


def cache_own_player(L):
    """EMS's cache holds the own save's PlayerInfo from before the join; ResetCustomSave calls are recorded"""
    L.execute('''
        local function save(name) return { name = name, IsValid = function() return true end } end
        local entries = { { k = "PlayerInfo@cso@S1", o = save("own") }, { k = "PlayerInfo@cso@''' + COOP + '''", o = save("coop") },
                          { k = "General@cso@S1", o = save("general") } }
        EMSOBJ.CachedCustomSaves = { ForEach = function(_, fn)
            for _, e in ipairs(entries) do fn(e.k, { get = function() return e.o end }) end
        end }
        RESETS = {}
        EMSLIB.ResetCustomSave = function(_, ctx, obj, kind) RESETS[#RESETS + 1] = { name = obj.name, kind = kind, ctx = ctx } end''')


@test
def session_main_menu_exit_clears_own_cached_player(L, tmp):
    """report 2026-12-14: a guest who left through the pause menu's MAIN MENU loaded the own save with the pre-join
    character (EMS's cached PlayerInfo, not the copied file), and the next save wrote it over the co-op one"""
    menu_session(L, tmp)
    cache_own_player(L)
    L.execute('GAME_SAVE()')
    L.execute(MENU_LOAD)
    L.execute(MENU_LOADED)
    L.execute('TICK(8)')
    check(L.eval('session.state()') == "idle", "left the session at the main menu (%s)" % L.eval('session.state()'))
    check(L.eval('#RESETS') == 1 and L.eval('RESETS[1].name') == "own" and L.eval('RESETS[1].kind') == 1,
          "the own save's cached PlayerInfo is cleared (ClearMemory) (%s)" % L.eval('#RESETS'))
    check(L.eval('RESETS[1].ctx == GI') is True, "the game instance is the context at the menu")


@test
def session_load_menu_exit_clears_own_cached_player(L, tmp):
    """the game's Load menu picked the own save while joined: that load must read the copied co-op character"""
    menu_session(L, tmp)
    cache_own_player(L)
    L.execute('GAME_SAVE()')
    L.execute('CURRENT = "S1"; session.on_load_level()')
    check(L.eval('#RESETS') == 1 and L.eval('RESETS[1].name') == "own" and L.eval('RESETS[1].kind') == 1,
          "the own save's cached PlayerInfo is cleared before the game's load reads it (%s)" % L.eval('#RESETS'))
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")).startswith(b"EMSH Player.sav of " + COOP.encode()),
          "the file that load reads is the co-op character")


@test
def session_main_menu_exit_needs_no_ticks(L, tmp):
    """kit 2026-10-30 11:58 + 12:05: the game's MAIN MENU button destroys every player first, so nothing ticks at the
    menu - the exit is polled from the level load on (game thread), and a save still running is waited out."""
    menu_session(L, tmp)
    L.execute('ASYNC = nil; ' + GAME_LOOPS)
    L.execute('SAVING = 3; ' + MENU_LOAD)
    check(L.eval('ASYNC') is not None, "polling from the level load on")
    L.execute('ASYNC(); ASYNC(); ASYNC(); ASYNC(); ASYNC()')
    check(L.eval('session.state()') == "joined", "a save runs: still waiting")
    L.execute('SAVING = 0; ASYNC()')
    check(L.eval('session.state()') == "idle", "left once the save was done, without a tick (%s)" % L.eval('session.state()'))
    check(L.eval('require("mirror.slotguard").log_read()') is None and L.eval('CURRENT') == "S1",
          "session closed, Continue on the own save (%s)" % L.eval('CURRENT'))
    check(L.eval('BLOBS_OUT["where"]') == "own", "the host is told at once (%s)" % L.eval('BLOBS_OUT["where"]'))
    check(L.eval('ASYNC()') is True, "the poll stops")


@test
def session_main_menu_keeps_the_home_bed_for_the_own_world(L, tmp):
    """kit 2026-10-30 11:53: idle at the main menu after a menu exit, the home bed went onto the menu's controller
    (the current save already named the own save), a save was asked and the pending bed was dropped."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('PC.RespawnPointEnabled = true; PC.RespawnLoc = { Translation = { X = 100, Y = 200, Z = 300 }, '
              'Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    L.execute('MAP_HOOKS = {}; function RegisterLoadMapPostHook(fn) MAP_HOOKS[#MAP_HOOKS + 1] = fn end; '
              'HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = pre; return true end')
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('for _, fn in ipairs(TICKS) do fn(0.5) end')
    L.execute('session.set_peer_locator(function() return { X = 0, Y = 0, Z = 0 } end)')
    join_and_arrive(L)
    check(L.eval('session.in_world()') and bed_now(L) == HOST_BED, "joined with the host-world bed")
    L.execute(MENU_LOAD)
    L.execute(MENU_LOADED)
    saves0 = L.eval('SAVES')
    L.execute('TICK(20)')
    check(L.eval('session.state()') == "idle", "left at the main menu (%s)" % L.eval('session.state()'))
    check("home|S1" in beds_file(tmp), "home bed still pending for the own world")
    check(L.eval('SAVES') == saves0, "no save asked at the main menu")
    # Continue: the own world loads with a new player
    L.execute('local p = PLAYER; PLAYER = setmetatable({ GetAddress = function() return 8 end }, { __index = p }); '
              'for _, fn in ipairs(NEW_PLAYER) do fn() end')
    L.execute('TICK(14)')
    check(bed_now(L) == HOME_BED and "home|S1" not in beds_file(tmp), "home bed back in the own world (%s)" % bed_now(L))


@test
def session_permadeath_quit_while_joined(L, tmp):
    """A permadeath quit deletes the co-op save on the way to the main menu: closed at once, own save as it was."""
    before = menu_session(L, tmp)
    for n in os.listdir(os.path.join(saves(tmp), COOP)):
        os.remove(os.path.join(saves(tmp), COOP, n))
    L.execute(MENU_LOAD)
    L.execute(MENU_LOADED)
    L.execute('TICK(2)')
    check(L.eval('session.state()') == "idle", "left the session (%s)" % L.eval('session.state()'))
    check(L.eval('require("mirror.slotguard").log_read()') is None, "session log closed (no retry at the next start)")
    check(snapshot(tmp, "S1") == before, "own save untouched")
    check(L.eval('note_has(...)', "The game deleted your co-op character"), "player told what happened")
    check(L.eval('CURRENT') == "S1", "Continue points at the own save (%s)" % L.eval('CURRENT'))


@test
def session_join_refused_without_backup(L, tmp):
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('require("mirror.backups").take = function() return nil, "disk full" end')
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    check(L.eval('session.state()') == "idle" and L.eval('BLOBS_OUT["req"]') is None, "no backup -> no join request")
    check(L.eval('note_has(...)', "Your disk is full"), "player told the real cause (disk full)")
    check(L.eval('session.backup_problem(...)', "can't write x.mirror-new: Permission denied") == "files_blocked", "permission denied -> blocked message")
    check(L.eval('session.backup_problem(...)', "can't create C:\\x") == "backup_failed", "anything else -> the general message")


@test
def session_bad_host_world_refused(L, tmp):
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    bad = world_files(); bad["Level.sav"] = b"GVAS not ours" * 4
    host_answers(L, bad)
    L.execute('TICK(4)')
    check(L.eval('session.state()') == "idle" and not os.path.exists(os.path.join(saves(tmp), COOP, "Level.sav")),
          "bad host world: not joined, nothing written")
    check(L.eval('note_has(...)', "arrived damaged. Please try again."), "player told")


def crash_state(L, tmp, step, half=False):
    """S1 + a co-op save with the co-op character, and a session log at `step`; then a fresh start."""
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"coop")
    session_rt(L, tmp)
    L.execute('local d = ... ; require("mirror.backups").configure{ saves_dir = d }; '
              'require("mirror.slotguard").configure{ saves_dir = d, coop_base = "SurrounSync_Session" }', saves(tmp))
    stamp = L.eval('require("mirror.slotguard").stamp("S1")')
    L.eval('require("mirror.slotguard").log_write(...)', L.table_from(
        {"step": step, "own": "S1", "coop": COOP, "own_stamp": stamp, "home": "1.0 2.0 3.0 4.0"}))
    if half:
        p = os.path.join(saves(tmp), "S1", "Player.sav")
        os.replace(p, p + ".mirror-old")
    return snapshot(tmp, "S1"), snapshot(tmp, COOP)


@test
def session_recovery_by_step(L, tmp):
    import tempfile as tf
    results = {}
    for step, half in (("building", False), ("joined", False), ("leaving", True), ("home", False)):
        t2 = tf.mkdtemp(prefix="mirror_rec_")
        os.environ["LOCALAPPDATA"] = t2
        L2 = fresh(t2)
        own0, coop0 = crash_state(L2, t2, step, half)
        L2.execute('session.preinit(CFG)')
        own = snapshot(t2, "S1")
        log_left = os.path.exists(os.path.join(saves(t2), "mirror_coop_session.txt"))
        purged = not os.path.exists(os.path.join(saves(t2), COOP, "Player.sav"))
        if step in ("building", "home"):
            ok = all(own.get(k) == v for k, v in own0.items() if not k.endswith(".mirror-old"))
        else:
            ok = all(own.get(k) == coop0[k] for k in ("Player.sav", "PlayerInfo.sav", "_SDQuests.sav", "_SkillTree.sav")) \
                and own["Level.sav"] == own0["Level.sav"] and not os.path.exists(os.path.join(saves(t2), "S1", "Player.sav.mirror-old"))
        results[step] = (ok, log_left, purged)
        shutil.rmtree(t2, ignore_errors=True)
    os.environ["LOCALAPPDATA"] = tmp
    check(results["building"] == (True, False, True), "building: own untouched, co-op emptied, log gone %s" % (results["building"],))
    check(results["joined"] == (True, False, True), "joined: co-op character copied home, co-op emptied %s" % (results["joined"],))
    check(results["leaving"] == (True, False, True), "leaving (died mid copy): whole set redone, no leftovers %s" % (results["leaving"],))
    check(results["home"] == (True, False, True), "home: nothing copied again %s" % (results["home"],))


REALM = "4R5BJRNGWF"


def realm_character(tag=b"realmchar"):
    return {"Player.sav": EMSH + tag + b" player" * 20, "PlayerInfo.sav": EMSH + tag + b" info",
            "_SDQuests.sav": EMSH + tag + b" quests", "_SkillTree.sav": EMSH + tag + b" skills"}


@test
def guard_realm_build_read_and_never_home(L, tmp):
    """A Realm session's co-op save: world + Realm character in, read back out; the character never goes into the own save."""
    guard(L, tmp)
    make_slot(tmp, "S1")
    own0 = snapshot(tmp, "S1")
    hw, ch = world_files(b"realm"), realm_character()
    log_write(L, step="building", own="S1", coop=COOP, realm=REALM, gen="3", own_stamp="x")
    r = L.eval('slotguard.build_realm(...)', COOP, lua_files(L, hw), lua_files(L, ch))
    check(first(r) is True, "Realm save built: %s" % (r,))
    coop = snapshot(tmp, COOP)
    check(all(coop.get(k) == v for k, v in hw.items()), "co-op save holds the Realm's world")
    check(all(coop.get(k) == v for k, v in ch.items()), "co-op save holds the Realm character + sidecars")
    t = L.eval('{ slotguard.read_realm(...) }', COOP)
    w2, c2 = t[1], t[2]
    check(w2 is not None and all(w2[k] == v.decode("latin-1") or w2[k] == v for k, v in hw.items() if k != "Thumb.sav"),
          "read_realm returns the world")
    check(c2 is not None and c2["_SDQuests.sav"] is not None, "read_realm returns the character")
    r = L.eval('slotguard.copy_character_home(...)', COOP, "S1")
    check(first(r) is None, "copy_character_home refuses a Realm session")
    check(snapshot(tmp, "S1") == own0, "own save untouched")
    L.eval('slotguard.purge(...)', COOP)
    r = L.eval('slotguard.build_realm(...)', COOP, lua_files(L, hw), None)
    check(first(r) is True and "Player.sav" not in snapshot(tmp, COOP), "no Realm character yet: world only (fresh character)")
    log_write(L, step="joined", own="S1", coop=COOP, own_stamp="x")
    r = L.eval('slotguard.build_realm(...)', COOP, lua_files(L, hw), None)
    check(first(r) is None, "build_realm refuses a log that isn't a Realm session")
    log_write(L, step="building", own="S1", coop=COOP, realm=REALM, own_stamp="x")
    r = L.eval('slotguard.build_realm(...)', COOP, lua_files(L, {"Level.sav": b"junk"}), None)
    check(first(r) is None, "a broken world isn't built")


@test
def session_startup_leaves_realm_session_to_realms(L, tmp):
    """A crash in a Realm: the session code must not copy the Realm character into the own save or purge it."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    guard(L, tmp)
    own0 = snapshot(tmp, "S1")
    log_write(L, step="joined", own="S1", coop=COOP, realm=REALM, gen="2", own_stamp="x")
    L.eval('slotguard.build_realm(...)', COOP, lua_files(L, world_files(b"realm")), lua_files(L, realm_character()))
    L.execute('session.preinit(CFG)')
    check(snapshot(tmp, "S1") == own0, "own save untouched")
    check(os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "the Realm session log is kept")
    check(snapshot(tmp, COOP).get("Player.sav") == realm_character()["Player.sav"], "the Realm save is kept")


REALM_FAKES = r'''
local dir = ...
REALM_ID = "4R5BJRNGWF"
SENT, ROLE, HOSTED, RESPAWNS = {}, nil, 0, 0
local lk = package.loaded["mirror.link"]
lk.dir = function() return dir end
lk.bridge_cmd = function(t) SENT[#SENT + 1] = t; return true end
lk.flush_cmds = function() end
package.loaded["mirror.menu"] = { role = function() return ROLE end, realm_host = function() HOSTED = HOSTED + 1 end,
    realm_join = function(s, w) JOINED = s end, realm_stop = function() ROLE = nil end }
PC.Svr_RequestRespawn_Random = function() RESPAWNS = RESPAWNS + 1 end
CFG.realms = { enabled = true }
realmplay = require("mirror.realmplay")
OPS = {}
function ANSWER(verb, text)
    for i = #SENT, 1, -1 do
        local seq, v = SENT[i]:match("^realm (%d+) (%S+)")
        if v == verb and not OPS[seq] then
            OPS[seq] = verb .. " " .. text
            local out = { "realms on 1", "lease " .. REALM_ID .. " held" }
            for s, x in pairs(OPS) do out[#out + 1] = "op " .. s .. " " .. x end
            out[#out + 1] = "END\n"
            local f = REAL.open(dir .. "\\mirror_realms.txt", "wb")
            f:write(table.concat(out, "\n"))
            f:close()
            return true
        end
    end
    return false
end
function LAST(verb) for i = #SENT, 1, -1 do if SENT[i]:match("^realm %d+ (%S+)") == verb then return SENT[i] end end end
function RTICK(n, dt)
    for _ = 1, n or 1 do
        require("mirror.util").new_frame()
        require("mirror.animgate").tick()
        for _, fn in ipairs(TICKS) do fn(dt or 0.5) end
        session.tick(dt or 0.5)
        if SAVING > 0 then SAVING = SAVING - 1 end
    end
end
'''


@test
def realmplay_host_session(L, tmp):
    """Open a Realm nobody hosts: claim, download, own save kept, Realm save built and loaded, fresh character
    respawned, saves uploaded with the Realm character stored, firewall keeps saves in the Realm, leave goes home."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('realmplay.init(CFG)')
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    L.execute('realmplay.start(...)', REALM)
    check(L.eval('LAST("claim")') is not None, "lease claimed")
    L.eval('ANSWER("claim", "ok won 2")')
    L.execute('RTICK(1)')
    check(L.eval('LAST("download")') is not None, "newest world asked for")
    hw = world_files(b"realm")
    for n, d in hw.items():
        write(os.path.join(rdir, "down", n), d)
    write(os.path.join(rdir, "down", "mirror_coop_bed_names.txt"), b"1 2 3|Realm bed\n")
    write(os.path.join(rdir, "down", "mirror_host_settings.txt"), b"pvp on\n")
    L.eval('ANSWER("download", "ok 2 5")')
    L.execute('RTICK(3)')   # (a mod save starts 2 frames later, once animation is on the game thread)
    check(L.eval('SAVES') == 1 and L.eval('CURRENT') == "S1", "own world saved first")
    own_after_save = snapshot(tmp, "S1")
    L.execute('RTICK(5)')
    coop = snapshot(tmp, COOP)
    check(L.eval('LOADS[#LOADS]') == COOP and L.eval('CURRENT') == COOP, "the Realm save was loaded")
    check(all(coop.get(k) == v for k, v in hw.items() if k != "Slot.sav"), "Realm save holds the Realm's world")
    check("Player.sav" not in coop, "no Realm character yet: fresh")
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    check(t is not None and t["realm"] == REALM and t["gen"] == "2" and t["own"] == "S1", "session log names the Realm + generation")
    L.execute('RTICK(8)')
    check(L.eval('RESPAWNS') == 1 and L.eval('HOSTED') == 1, "fresh character respawned, hosting started")
    check(L.eval('(realmplay.state())') == "playing", "playing (%s)" % L.eval('(realmplay.state())'))
    # (report 2026-10-31: the bridge heartbeats the lease only while the game confirms hosting, every 30 s)
    check(L.eval('LAST("hosting")') == "realm %d hosting %s" % (L.eval('tonumber(LAST("hosting"):match("^realm (%d+)"))') or 0, REALM),
          "the game confirms hosting the Realm: %s" % L.eval('LAST("hosting")'))
    L.execute('function NHOST() local n = 0; for _, s in ipairs(SENT) do if s:match("^realm %d+ hosting ") then n = n + 1 end end; return n end')
    L.execute('H0 = NHOST(); RTICK(4); H1 = NHOST(); local c = os.clock; HC = c; os.clock = function() return c() + 31 end; RTICK(1); H2 = NHOST(); os.clock = HC')
    check(L.eval('H1') == L.eval('H0') and L.eval('H2') == L.eval('H0') + 1, "...once every 30 s (%s %s %s)" % (L.eval('H0'), L.eval('H1'), L.eval('H2')))
    os.makedirs(os.path.join(saves(tmp), "MenuSlot"), exist_ok=True)
    L.execute('CURRENT = "MenuSlot"; require("mirror.save_guard").run_before_save(); PC:SaveGameToSlot()')
    check(L.eval('CURRENT') == COOP and os.listdir(os.path.join(saves(tmp), "MenuSlot")) == [], "firewall: saves stay in the Realm save")
    live = os.path.join(rdir, "live")
    bags = L.eval('session.data_file("mirror_coop_bags.txt")')
    check(os.path.normcase(bags) == os.path.normcase(os.path.join(live, "mirror_coop_bags.txt")), "bag owners go to the Realm: %s" % bags)
    check(read(os.path.join(live, "mirror_coop_bed_names.txt")) == b"1 2 3|Realm bed\n", "the Realm's bed names are in use")
    check(L.eval('require("mirror.hostrules").my_value("pvp")') == "on", "the Realm's host rules apply")
    write(bags, b"4 5 6|Ann's bag\n")
    L.execute('RTICK(130)')
    up = L.eval('LAST("upload")')
    check(up is not None and up.endswith(" 3"), "an upload of generation 3 after a save: %s" % up)
    staged = {n: read(os.path.join(rdir, "up", n)) for n in os.listdir(os.path.join(rdir, "up"))}
    check(staged.get("Level.sav") == hw["Level.sav"] and "Player.sav" not in staged, "upload holds the world, not the character")
    check(staged.get("mirror_coop_bags.txt") == b"4 5 6|Ann's bag\n" and staged.get("mirror_host_settings.txt", b"").startswith(b"pvp on"),
          "upload carries the Realm's sidecars")
    stored = os.path.join(rdir, "character", "Player.sav")
    check(os.path.exists(stored) and read(stored).startswith(b"EMSH Player.sav of " + COOP.encode()),
          "Realm character stored from the Realm save")
    L.eval('ANSWER("upload", "ok 3 1234")')
    L.execute('RTICK(1)')
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    check(t["gen"] == "3", "session log follows the generation")
    L.execute('realmplay.leave()')
    # (the game's load puts a new player in the world: realmplay counts home only then, not at the save name)
    L.execute('local gl = GI.Event_LoadLevel; GI.Event_LoadLevel = function(s, l) gl(s, l); local p = {}; '
              'for k, v in pairs(PLAYER) do p[k] = v end; p.addr = 8; p.GetAddress = function() return 8 end; PLAYER = p end')
    L.execute('RTICK(6)')
    check(L.eval('LAST("upload")').endswith(" 4"), "final upload at the end")
    L.eval('ANSWER("upload", "ok 4 1234")')
    L.execute('RTICK(4)')   # (the home load runs 2 frames after go_home)
    check(L.eval('LAST("release")') is not None, "lease released")
    L.execute('H3 = NHOST(); local c = os.clock; os.clock = function() return c() + 100 end; RTICK(2); H4 = NHOST(); os.clock = HC')
    check(L.eval('H4') == L.eval('H3'), "no hosting confirmation after the release")
    check(L.eval('LOADS[#LOADS]') == "S1", "back in the own save")
    check(not os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "session log gone")
    check("Player.sav" not in snapshot(tmp, COOP), "Realm save emptied")
    check(snapshot(tmp, "S1") == own_after_save, "own save untouched after its pre-Realm save")
    L.execute('RTICK(4)')
    check(L.eval('(realmplay.state())') == "idle", "Realm session over")
    check(read(os.path.join(rdir, "world", "head.txt")) == b"gen=4\n", "local world copy at generation 4")
    check(read(os.path.join(rdir, "world", "mirror_coop_bags.txt")) == b"4 5 6|Ann's bag\n", "local world copy keeps the sidecars")
    check("SurrounSyncRealms" not in L.eval('session.data_file("mirror_coop_bags.txt")'), "home: the own files again")
    check(L.eval('require("mirror.hostrules").my_value("pvp")') == "off", "home: my own host rules again")


@test
def realmplay_tab_model(L, tmp):
    """The REALMS tab's model: one row per listed Realm with the right button (OPEN / JOIN / START / none) and info,
    free only without a Realm or co-op session; inside a Realm the current one with its step text."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('realmplay.init(CFG)')
    write(os.path.join(link_dir, "mirror_realms.txt"), (
        "realms on 1\n"
        "realm 4R5BJRNGWF owner - 3 2 - Our Farm\n"
        "realm 7K2M9P4Q1Z member 76561197960266730 5 3 Ann_B Ann's Base\n"
        "realm 8ABCDEFGHJ owner - 0 1 - Empty One\n"
        "realm 9ABCDEFGHK offline - 0 0 - Old Copy\n"
        "END\n").encode())
    L.execute('RTICK(5)')
    L.execute('M = realmplay.model()')
    check(L.eval('#M.rows') == 4 and L.eval('M.service') == "on" and L.eval('M.free') is True, "4 rows, service on, free")
    check(L.eval('M.rows[1].open') == "OPEN" and "2 members" in L.eval('M.rows[1].info') and "save" not in L.eval('M.rows[1].info'),
          "nobody hosts: OPEN (%s)" % L.eval('M.rows[1].info'))
    check(L.eval('M.rows[2].open') == "JOIN" and L.eval('M.rows[2].live') is True and "Ann B is playing" in L.eval('M.rows[2].info'),
          "hosted: JOIN + live (%s)" % L.eval('M.rows[2].info'))
    check(L.eval('M.rows[3].open') == "START", "owner of an empty Realm: START")
    check(L.eval('M.rows[4].open') is None and "out of reach" in L.eval('M.rows[4].info'), "offline copy: no button")
    # the row's remove button: owner DELETE, member LEAVE, offline copy REMOVE (user 2026-10-30: no way to remove one)
    check([L.eval('M.rows[%d].remove' % i) for i in range(1, 5)] == ["DELETE", "LEAVE", "DELETE", "REMOVE"],
          "remove buttons: %s" % [L.eval('M.rows[%d].remove' % i) for i in range(1, 5)])
    L.execute('realmplay.remove("7K2M9P4Q1Z")')
    check(LAST_IS(L, "leave", "7K2M9P4Q1Z"), "a member's LEAVE sends leave")
    L.execute('realmplay.remove("9ABCDEFGHK")')
    check(LAST_IS(L, "forget", "9ABCDEFGHK"), "an offline copy's REMOVE only forgets it here")
    L.execute('realmplay.remove("8ABCDEFGHJ")')
    check(LAST_IS(L, "delete", "8ABCDEFGHJ"), "the owner's DELETE sends delete")
    n_rm = L.eval('#SENT')
    L.execute('ROLE = "host"; realmplay.remove("8ABCDEFGHJ"); ROLE = nil')
    check(L.eval('#SENT') == n_rm, "not while hosting co-op")
    check(L.eval('M.current') is None and L.eval('M.hosting') is False, "no current Realm")
    L.execute('ROLE = "host"; M = realmplay.model()')
    check(L.eval('M.free') is False, "hosting co-op: not free to open a Realm")
    L.execute('ROLE = nil; realmplay.start(REALM_ID); M = realmplay.model()')
    check(L.eval('M.current and M.current.name') == "Our Farm" and L.eval('M.free') is False, "opening: current Realm shown")
    check(L.eval('M.state') == "Asking the Realm who's playing..." and L.eval('M.rows[1].here') is True, "step text + here mark")
    n = L.eval('#SENT')
    L.execute('realmplay.refresh_list(false)')
    check(L.eval('#SENT') == n, "list refresh rate-limited")


@test
def realmplay_open_on_a_new_unsaved_game(L, tmp):
    """OPEN on a brand-new game the game hasn't saved yet (no Player.sav; player report 2026-10-30: "load one of your
    own saves" right after making a new save): the game is saved first and the Realm opens; a co-op slot is still
    refused."""
    make_slot(tmp, "S1")
    os.remove(os.path.join(saves(tmp), "S1", "Player.sav"))
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('realmplay.init(CFG)')
    check(not os.path.exists(os.path.join(saves(tmp), "S1", "Player.sav")), "(setup) S1 has no Player.sav yet")
    L.execute('realmplay.start(REALM_ID); M = realmplay.model()')
    check(L.eval('M.current') is None and L.eval('note_has("Saving your game first")') is True, "saves first instead of refusing")
    L.execute('RTICK(10)')
    check(os.path.exists(os.path.join(saves(tmp), "S1", "Player.sav")) and L.eval('SAVES') >= 1, "the game saved into S1")
    L.execute('M = realmplay.model()')
    check(L.eval('M.current ~= nil') is True, "then the Realm opens")
    check(not L.eval('note_has("Load one of your own saves first, then open the Realm.")'), "never told to load a save")


@test
def realmplay_open_refused_on_a_coop_slot(L, tmp):
    """A co-op slot as the current save is still refused (with its reason logged), and no save is asked."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('realmplay.init(CFG)')
    make_slot(tmp, "SurrounSync_Session_2")
    L.execute('CURRENT = "SurrounSync_Session_2"; realmplay.start(REALM_ID); M = realmplay.model()')
    check(L.eval('M.current') is None and L.eval('note_has("Load one of your own saves first, then open the Realm.")') is True,
          "co-op slot: refused")
    L.execute('RTICK(6)')
    check(L.eval('SAVES') == 0 and L.eval('realmplay.model().current') is None, "no save asked, nothing opened")


@test
def realmplay_card_name_from_late_list(L, tmp):
    """Opened before the list came in (dev/KEY path): the card shows the code, then the Realm's name once listed."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('realmplay.init(CFG)')
    L.execute('realmplay.start(REALM_ID); M = realmplay.model()')
    code = L.eval('require("mirror.realm").code(REALM_ID)')
    check(L.eval('M.current.name') == code, "no list yet: card shows the code (%s)" % L.eval('M.current.name'))
    write(os.path.join(link_dir, "mirror_realms.txt"), b"realms on 1\nrealm 4R5BJRNGWF owner - 3 2 - Our Farm\nEND\n")
    L.execute('RTICK(5); M = realmplay.model()')
    check(L.eval('M.current.name') == "Our Farm", "list arrived: card shows the name (%s)" % L.eval('M.current.name'))


@test
def realmplay_members_and_left_guest(L, tmp):
    """A guest who left a world (link role still "guest", session idle) may open Realms; a visiting member gets the
    card with every member listed, the ones playing first (hosting / here)."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('realmplay.init(CFG)')
    write(os.path.join(link_dir, "mirror_realms.txt"), (
        "realms on 1\n"
        "realm 7K2M9P4Q1Z member 76561197960266730 5 3 Ann_B Ann's Base\n"
        "member 7K2M9P4Q1Z member - 0 Cy\n"
        "member 7K2M9P4Q1Z owner 76561197960266730 1790000000 Ann B\n"
        "member 7K2M9P4Q1Z member 76561197960266731 1790000000 Test-guest\n"
        "member 4R5BJRNGWF owner - 0 Stray\n"
        "END\n").encode())
    L.execute('RTICK(5)')
    L.execute('ROLE = "guest"; M = realmplay.model()')
    check(L.eval('M.free') is True and L.eval('M.current') is None, "left guest (role guest, idle): free to open")
    L.execute('package.loaded["mirror.link"].lobby = function() return { name = "Test-guest", peer = { name = "Ann B", connected = true } } end')
    L.execute('session.realm_joined = function() return "7K2M9P4Q1Z" end; M = realmplay.model()')
    check(L.eval('M.visiting') is True and L.eval('M.current.id') == "7K2M9P4Q1Z", "visiting member: card shown")
    people = L.eval('M.current.people')
    check(people == "Ann B (owner) - hosting     Test-guest - here     Cy", "who's in, playing first: %r" % people)
    check(L.eval('#require("mirror.realm").find("7K2M9P4Q1Z").people') == 3, "a member line of another Realm is not attached")
    L.execute('ROLE = "host"; session.realm_joined = function() return nil end; M = realmplay.model()')
    check(L.eval('M.free') is False, "hosting: not free")
    # user 2026-10-30: a friend whose join never finished stayed connected at home and the host's card said "here"
    L.execute('''
        package.loaded["mirror.phase1"] = { peer_where = function() return WHERE end }
        package.loaded["mirror.link"].lobby = function() return { name = "Ann B", peer = { name = "Test-guest", connected = true } } end
        function PEOPLE() local s = {} for i, e in ipairs(realmplay._people_list(require("mirror.realm").find("7K2M9P4Q1Z"), true)) do s[i] = e.label end return table.concat(s, " | ") end
        WHERE = "own"
    ''')
    check(L.eval('PEOPLE()') == "Ann B (owner) - hosting | Cy | Test-guest",
          "connected but at home: not here (%r)" % L.eval('PEOPLE()'))
    L.execute('WHERE = "joined"')
    check(L.eval('PEOPLE()') == "Ann B (owner) - hosting | Test-guest - here | Cy",
          "joined: here (%r)" % L.eval('PEOPLE()'))
    # user 2026-10-30: 3 players in a Realm, a guest saw only the host - the other guest (not a Steam friend: the
    # roster names it by its id) stayed grey
    write(os.path.join(link_dir, "mirror_realms.txt"), (
        "realms on 1\n"
        "realm 7K2M9P4Q1Z member 76561197960266730 5 4 Ann_B Ann's Base\n"
        "member 7K2M9P4Q1Z owner 76561197960266730 1790000000 Ann B\n"
        "member 7K2M9P4Q1Z member 76561197960266731 1790000000 Test-guest\n"
        "member 7K2M9P4Q1Z member 76561197960266733 1790000000 Dee\n"
        "member 7K2M9P4Q1Z member - 0 Cy\n"
        "END\n").encode())
    L.execute('RTICK(5)')
    L.execute('''
        local host_link = { peer_where = function() return "host" end }
        local mate = { peer_where = function() return "joined" end }
        package.loaded["mirror.peers"] = { each = function(n, fn) fn(host_link, nil); fn(mate, { name = "76561197960266733", id = "76561197960266733" }) end }
        package.loaded["mirror.link"].lobby = function() return { name = "Test-guest", id = "76561197960266731",
            peer = { name = "Ann B", id = "76561197960266730", connected = true } } end
    ''')
    check(L.eval('PEOPLE()') == "Ann B (owner) - hosting | Test-guest - here | Dee - here | Cy",
          "a guest sees the other guest here too, known by its Steam id (%r)" % L.eval('PEOPLE()'))


@test
def realmplay_first_list_waits_for_the_bridge(L, tmp):
    """The bridge deletes its command file at start: the first list waits until its Realms file was written this
    run (an old file doesn't count), then goes once; the page asking early doesn't lose it."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    write(os.path.join(link_dir, "mirror_realms.txt"), b"realms on 1\nEND\n")   # last run's file
    L.execute('realmplay.init(CFG); RTICK(5); realmplay.refresh_list(true); RTICK(3)')
    lists = lambda: L.eval('(function() local n = 0; for _, s in ipairs(SENT) do if s:match("^realm %d+ list") then n = n + 1 end end; return n end)()')
    check(lists() == 0, "bridge not up yet (old Realms file): no list sent (%d)" % lists())
    write(os.path.join(link_dir, "mirror_realms.txt"), ("realms on %d\nEND\n" % int(time.time())).encode())
    L.execute('RTICK(5)')
    check(lists() == 1, "bridge wrote its file this run: the waiting list goes once (%d)" % lists())


@test
def current_slot_when_ems_never_confirms(L, tmp):
    """In-game EMS DoesSaveSlotExist never said yes: the current save must still count (its folder is on disk),
    not the newest save - after a Realm that was the Realm's co-op slot and START refused."""
    make_slot(tmp, "S1")
    make_slot(tmp, "SurrounSync_Session_1", b"coop")
    session_rt(L, tmp)
    L.execute('EMSLIB.DoesSaveSlotExist = function() return false end; CURRENT = "S1"; session.preinit(CFG)')
    cur = L.eval('(session.current_slot())')
    check(cur == "S1", "current slot = the EMS current save on disk (%s)" % cur)
    L.execute('CURRENT = "..\\\\x"')
    check(L.eval('require("mirror.slotguard").on_disk(CURRENT)') is False, "a name with path characters is never a slot")


@test
def realmplay_host_menu_exit_needs_no_ticks(L, tmp):
    """A Realm host's MAIN MENU: the game destroys every player first, so nothing ticks at the menu, and the final
    upload's answer (handed out by realm.tick) never came - the Realm save and the session log stayed."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('session.on_main_menu = function(fn) MAIN_MENU = fn end; ASYNC = nil; ' + GAME_LOOPS)
    L.execute('realmplay.init(CFG)')
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    L.execute('realmplay.start(...)', REALM)
    L.eval('ANSWER("claim", "ok won 2")')
    L.execute('RTICK(1)')
    for n, d in world_files(b"realm").items():
        write(os.path.join(rdir, "down", n), d)
    L.eval('ANSWER("download", "ok 2 5")')
    L.execute('RTICK(16)')
    check(L.eval('(realmplay.state())') == "playing", "hosting the Realm (%s)" % L.eval('(realmplay.state())'))
    L.execute('MAIN_MENU(); PLAYER = nil')
    check(L.eval('LAST("upload")') is not None and L.eval('ASYNC') is not None, "final upload sent, polling at the menu")
    L.eval('ANSWER("upload", "ok 3 1234")')
    # (no game tick since: the poll steps the bridge's answers itself)
    L.execute('local c = os.clock(); os.clock = function() return c + 10 end')
    for _ in range(4):
        L.execute('if ASYNC then ASYNC() end')
    check(L.eval('LAST("release")') is not None, "lease released")
    check(L.eval('require("mirror.slotguard").log_read()') is None, "Realm session log closed")
    check(not os.path.exists(os.path.join(saves(tmp), COOP, "Level.sav")), "Realm save emptied")
    check(L.eval('(realmplay.state())') == "idle" and L.eval('CURRENT') != COOP, "done, Continue not on the Realm save (%s)" % L.eval('CURRENT'))
    check(L.eval('ASYNC()') is True, "the poll stops")


@test
def realm_guest_main_menu_exit(L, tmp):
    """A Realm guest's MAIN MENU: the guest's exit is session.lua's (realmplay's is the host's) - the Realm character
    goes to the Realm's store, the session closes, the own save is untouched."""
    before, rdir = realm_guest_session(L, tmp)
    check(L.eval('session.state()') == "joined", "in the Realm (%s)" % L.eval('session.state()'))
    L.execute('MAP_HOOKS = {}; function RegisterLoadMapPostHook(fn) MAP_HOOKS[#MAP_HOOKS + 1] = fn end; '
              'HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = pre; return true end; '
              'for _, fn in ipairs(TICKS) do fn(0.5) end; '
              'ASYNC = nil; ' + GAME_LOOPS)
    L.execute('GAME_SAVE(); SAVING = 0')
    coop_player = read(os.path.join(saves(tmp), COOP, "Player.sav"))
    L.execute(MENU_LOAD)
    for _ in range(5):
        L.execute('if ASYNC then ASYNC() end')
    check(L.eval('session.state()') == "idle", "left at the main menu (%s)" % L.eval('session.state()'))
    check(read(os.path.join(rdir, "character", "Player.sav")) == coop_player, "Realm character stored")
    check(L.eval('require("mirror.slotguard").log_read()') is None, "session closed")
    check(snapshot(tmp, "S1") == before, "own save untouched")


@test
def realmplay_hosted_realm_joins_host(L, tmp):
    """Someone already hosts the Realm: the claim answer sends us to them as a normal join; nothing is saved or built."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    L.execute(REALM_FAKES, os.path.join(tmp, "SurrounDead"))
    L.execute('realmplay.init(CFG)')
    L.execute('realmplay.start(...)', REALM)
    L.eval('ANSWER("claim", "ok hosted 76561197960266730 Ann B")')
    L.execute('RTICK(2)')
    check(L.eval('LAST("download")') is not None and L.eval('JOINED') is None, "first visit: the world (with its starter) comes first")
    L.eval('ANSWER("download", "ok none")')
    L.execute('RTICK(2)')
    check(L.eval('JOINED') == "76561197960266730", "joined the lease holder")
    check(L.eval('SAVES') == 0 and L.eval('(realmplay.state())') == "idle", "nothing saved, no Realm session")


@test
def realmplay_list_member_needs_a_host(L, tmp):
    """Joined from the server list, nobody hosts: the claim's invited_only stops the start with a plain reason;
    no download, no save built, no join."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    L.execute(REALM_FAKES, os.path.join(tmp, "SurrounDead"))
    L.execute('realmplay.init(CFG)')
    own0 = snapshot(tmp, "S1")
    L.execute('realmplay.start(...)', REALM)
    L.eval('ANSWER("claim", "fail invited_only")')
    L.execute('RTICK(2)')
    check(L.eval('note_has("You joined it from the server list")'), "says why: a list member plays only while someone hosts")
    check(L.eval('LAST("download")') is None and L.eval('JOINED') is None, "no download, no join")
    check(L.eval('SAVES') == 0 and L.eval('(realmplay.state())') == "idle", "nothing saved, no Realm session")
    check(snapshot(tmp, "S1") == own0, "own save untouched")


@test
def realmplay_crash_rescue(L, tmp):
    """A crash inside a Realm: next start stores the Realm character and keeps the world for the next upload."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    guard(L, tmp)
    own0 = snapshot(tmp, "S1")
    log_write(L, step="joined", own="S1", coop=COOP, realm=REALM, gen="5", own_stamp="x")
    L.eval('slotguard.build_realm(...)', COOP, lua_files(L, world_files(b"crash")), lua_files(L, realm_character(b"crashchar")))
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('realmplay.init(CFG)')
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    check(read(os.path.join(rdir, "character", "Player.sav")) == realm_character(b"crashchar")["Player.sav"], "Realm character rescued")
    check(read(os.path.join(rdir, "pending", "base.txt")) == b"gen=5\n" and
          read(os.path.join(rdir, "pending", "Level.sav")) == world_files(b"crash")["Level.sav"], "world kept as pending on generation 5")
    check(not os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "session log cleared")
    check("Player.sav" not in snapshot(tmp, COOP), "Realm save emptied")
    check(snapshot(tmp, "S1") == own0, "own save untouched")


def big_world(tag=b"realm"):
    """a played Realm world: its Level.sav well over realm.SHRINK_BASE"""
    w = world_files(tag)
    w["Level.sav"] = EMSH + tag + b" level" * 20000
    return w


def realm_host_loaded(L, tmp, stored, last_map=None, opens_range=False):
    """own save S1, a Realm character stored, the Realm's played world downloaded and its co-op save loaded
    (last_map: the map the game opened last, gi.CurrentLevel; opens_range: the load lands in the Shooting Range)"""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    if last_map:
        L.execute('GI.CurrentLevel = FName(...)', last_map)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('realmplay.init(CFG)')
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    check(first(L.eval('require("mirror.realm").store_character(...)', REALM, lua_files(L, stored))) is True,
          "(setup) Realm character stored")
    L.execute('realmplay.start(...)', REALM)
    L.eval('ANSWER("claim", "ok won 2")')
    L.execute('RTICK(1)')
    hw = big_world()
    for n, d in hw.items():
        write(os.path.join(rdir, "down", n), d)
    L.eval('ANSWER("download", "ok 2 5")')
    L.execute('RTICK(3)')   # (the own world's save first)
    if opens_range:
        L.execute('IN_RANGE = true')
        realm_home_load(L)   # (sent home within these ticks: the home load's new player)
    L.execute('RTICK(5)')
    loads = [L.eval('LOADS[%d]' % i) for i in range(1, L.eval('#LOADS') + 1)]
    check(COOP in loads and (opens_range or read(os.path.join(saves(tmp), COOP, "Level.sav")) == hw["Level.sav"]),
          "(setup) the Realm save was loaded (%s)" % loads)
    return rdir, hw


def realm_home_load(L):
    # (the game's load puts a new player in the world: realmplay counts home only then)
    L.execute('local gl, a = GI.Event_LoadLevel, 7; GI.Event_LoadLevel = function(s, l) gl(s, l); a = a + 1; local p, n = {}, a; '
              'for k, v in pairs(PLAYER) do p[k] = v end; p.addr = n; p.GetAddress = function() return n end; PLAYER = p end')


@test
def realmplay_shooting_range_arrival(L, tmp):
    """DBG-20261031-003 (Take 37, 2026-10-31): a Realm load from outside a world opened the game's last map, the
    Shooting Range; it was hosted as the Realm and its first save uploaded the range's 2 KB map over the base. Now the
    load names the world map, and a Shooting Range arrival releases the lease, uploads and stores nothing, goes home."""
    stored = realm_character(b"keepme")
    rdir, _ = realm_host_loaded(L, tmp, stored, last_map="ShootingRange", opens_range=True)
    maps = [L.eval('LOADED_MAPS[%d]' % i) for i in range(1, L.eval('#LOADED_MAPS') + 1)]
    check(maps == ["LongdownValley"], "the load names the world map, not the game's last one (ShootingRange): %s" % maps)
    # the game opened the Shooting Range anyway
    L.execute('RTICK(8)')
    check(L.eval('(realmplay.state())') != "playing" and L.eval('HOSTED') == 0, "not hosted (%s)" % L.eval('(realmplay.state())'))
    check(L.eval('LAST("release")') is not None, "lease released at once")
    check(L.eval('note_has("opened the Shooting Range")') is True, "the player is told")
    L.execute('RTICK(6)')
    check(L.eval('LOADS[#LOADS]') == "S1", "back in the own save")
    L.execute('RTICK(4)')
    check(L.eval('LAST("upload")') is None, "nothing uploaded")
    check(read(os.path.join(rdir, "character", "Player.sav")) == stored["Player.sav"], "stored Realm character kept")
    check(not os.path.exists(os.path.join(rdir, "pending", "Level.sav")), "nothing kept to send later")
    check(L.eval('(realmplay.state())') == "idle" and L.eval('require("mirror.slotguard").log_read()') is None,
          "session over, its log closed (%s, %s)" % (L.eval('(realmplay.state())'), L.eval('require("mirror.slotguard").log_read()')))
    check(not L.eval('note_has("Back in your own world.")'), "the refusal's card isn't replaced by 'Back in your own world.'")


@test
def realmplay_collapsed_level_not_uploaded(L, tmp):
    """DBG-20261031-003: the Realm save's map collapsed to a fraction of the Realm's (the range's 2 KB Level over a
    452 KB base) - neither it nor the session's character replaces what is stored, at a save, at the leave, or kept."""
    stored = realm_character(b"keepme")
    rdir, hw = realm_host_loaded(L, tmp, stored)
    L.execute('RTICK(8)')
    check(L.eval('(realmplay.state())') == "playing", "(setup) playing (%s)" % L.eval('(realmplay.state())'))
    write(os.path.join(saves(tmp), COOP, "Level.sav"), EMSH + b"range level")
    L.execute('require("mirror.save_guard").run_before_save(); PC:SaveGameToSlot()')
    L.execute('RTICK(130)')
    check(L.eval('LAST("upload")') is None, "no upload after the save")
    check(read(os.path.join(rdir, "character", "Player.sav")) == stored["Player.sav"], "stored Realm character kept")
    check(L.eval('note_has("nothing is saved to the Realm")') is True, "the player is told")
    L.execute('realmplay.leave()')
    realm_home_load(L)
    L.execute('RTICK(10)')
    check(L.eval('LAST("upload")') is None, "no upload at the leave")
    check(L.eval('LAST("release")') is not None, "lease released")
    check(not os.path.exists(os.path.join(rdir, "pending", "Level.sav")), "nothing kept to send later")
    check(read(os.path.join(rdir, "world", "Level.sav")) == hw["Level.sav"], "the local Realm world is untouched")
    check(read(os.path.join(rdir, "character", "Player.sav")) == stored["Player.sav"], "...and the character still")
    check(L.eval('LOADS[#LOADS]') == "S1", "back in the own save")


@test
def realmplay_crash_rescue_skips_a_collapsed_world(L, tmp):
    """DBG-20261031-003: an unfinished Realm session whose map isn't the Realm's (the Shooting Range's) is not rescued:
    the stored character stays and nothing is kept to upload (the Take 37 rescue overwrote a character this way)."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    guard(L, tmp)
    own0 = snapshot(tmp, "S1")
    log_write(L, step="joined", own="S1", coop=COOP, realm=REALM, gen="5", own_stamp="x")
    range_world = world_files(b"range")
    L.eval('slotguard.build_realm(...)', COOP, lua_files(L, range_world), lua_files(L, realm_character(b"rangechar")))
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    stored = realm_character(b"keepme")
    check(L.eval('require("mirror.realm").store_world(...)', REALM, 5, lua_files(L, big_world())) == 5, "(setup) Realm world on this PC")
    check(first(L.eval('require("mirror.realm").store_character(...)', REALM, lua_files(L, stored))) is True, "(setup) character stored")
    L.execute('realmplay.init(CFG)')
    check(read(os.path.join(rdir, "character", "Player.sav")) == stored["Player.sav"], "stored Realm character kept")
    check(not os.path.exists(os.path.join(rdir, "pending", "Level.sav")), "nothing kept to send later")
    check(not os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "session log cleared")
    check("Player.sav" not in snapshot(tmp, COOP), "Realm save emptied")
    check(snapshot(tmp, "S1") == own0, "own save untouched")
    check(L.eval('note_has("nothing from it was kept")') is True, "the player is told")


@test
def realm_guest_shooting_range_exit(L, tmp):
    """DBG-20261031-003: a Realm guest whose load opened the Shooting Range leaves through the MAIN MENU - the range's
    character never replaces the stored Realm character."""
    stored = realm_character(b"keepme")
    before, rdir = realm_guest_session(L, tmp, character=stored)
    check(L.eval('session.state()') == "joined", "(setup) in the Realm (%s)" % L.eval('session.state()'))
    L.execute('MAP_HOOKS = {}; function RegisterLoadMapPostHook(fn) MAP_HOOKS[#MAP_HOOKS + 1] = fn end; '
              'HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = pre; return true end; '
              'for _, fn in ipairs(TICKS) do fn(0.5) end; '
              'ASYNC = nil; ' + GAME_LOOPS)
    L.execute('IN_RANGE = true; GAME_SAVE(); SAVING = 0')
    L.execute(MENU_LOAD)
    for _ in range(5):
        L.execute('if ASYNC then ASYNC() end')
    check(L.eval('session.state()') == "idle", "left at the main menu (%s)" % L.eval('session.state()'))
    check(read(os.path.join(rdir, "character", "Player.sav")) == stored["Player.sav"], "stored Realm character kept")
    check(snapshot(tmp, "S1") == before, "own save untouched")


@test
def realmplay_rescue_gives_up_after_5_starts(L, tmp):
    """hardening 2026-10-30: a Realm rescue that keeps failing kept the session record for good, and every co-op join
    and Realm was refused ("A co-op session isn't finished yet") - after 5 starts the character goes to Backups."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    guard(L, tmp)
    own0 = snapshot(tmp, "S1")
    log_write(L, step="joined", own="S1", coop=COOP, realm=REALM, gen="5", own_stamp="x")
    L.eval('slotguard.build_realm(...)', COOP, lua_files(L, world_files(b"stuck")), lua_files(L, realm_character(b"stuckchar")))
    L.execute('session.preinit(CFG)')
    L.execute(REALM_FAKES, os.path.join(tmp, "SurrounDead"))
    L.execute('require("mirror.realm").store_character = function() return nil, "disk full" end')
    L.execute('realmplay.init(CFG)')
    logf = os.path.join(saves(tmp), "mirror_coop_session.txt")
    check(os.path.exists(logf), "a failed rescue keeps the record for the next start")
    for _ in range(3):
        L.execute('realmplay.recover()')
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    check(os.path.exists(logf) and t is not None and t["tries"] == "4", "...four starts in, still kept (%s)" % (t and dict(t)))
    L.execute('realmplay.recover()')
    check(not os.path.exists(logf), "the fifth start closes it: no record blocks co-op any more")
    kept = [os.path.join(r, f) for r, _, fs in os.walk(tmp) if "Backups" in r for f in fs if f == "Player.sav"]
    check(any(read(p) == realm_character(b"stuckchar")["Player.sav"] for p in kept), "the Realm character is kept in Backups")
    check(snapshot(tmp, "S1") == own0, "own save untouched")


@test
def coop_rescue_gives_up_after_5_starts(L, tmp):
    """hardening 2026-10-30: the session log never kept `tries`, so a co-op character that couldn't be copied home
    was retried at every start forever and co-op stayed blocked - the 5-try give-up now comes."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    guard(L, tmp)
    own0 = snapshot(tmp, "S1")
    log_write(L, step="joined", own="S1", coop=COOP, own_stamp="x")
    L.eval('slotguard.seed_character("S1", ...)', COOP)
    L.execute('require("mirror.slotguard").copy_character_home = function() return nil, "locked" end')
    logf = os.path.join(saves(tmp), "mirror_coop_session.txt")
    L.execute('session.preinit(CFG)')   # (the first start)
    for _ in range(3):
        L.execute('session.startup_restore()')
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    check(os.path.exists(logf) and t is not None and t["tries"] == "4", "four starts: kept, counted (%s)" % (t and dict(t)))
    L.execute('session.startup_restore()')
    check(not os.path.exists(logf), "the fifth start closes it: co-op isn't blocked any more")
    check(snapshot(tmp, "S1") == own0, "own save untouched")


def create_rt(L, tmp):
    """own save S1, Realms on; the New Game Play hook and the main-menu callback captured for the test"""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = pre; return true end; '
              'session.on_main_menu = function(fn) MAIN_MENU = fn end')
    L.execute('realmplay.init(CFG)')
    L.execute('realmplay.create("Our Realm")')
    check(L.eval('LAST("create")').endswith(" create Our Realm"), "Realm created on the server: %s" % L.eval('LAST("create")'))
    L.eval('ANSWER("create", "ok %s Our Realm")' % REALM)
    L.execute('RTICK(1)')
    check(L.eval('(realmplay.state())') == "armed", "waiting for a New Game (%s)" % L.eval('(realmplay.state())'))
    return os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)


def press_play(L):
    L.execute('MAIN_MENU(); WORLD_PLAYER = PLAYER; PLAYER = nil')
    L.execute('for p, fn in pairs(HOOKS) do if p:find("PlayButton", 1, true) then fn() end end')


@test
def realmplay_create_new_world(L, tmp):
    """CREATE: the New Game's world saves only into a fresh co-op save, becomes generation 1, its character the starter."""
    rdir = create_rt(L, tmp)
    own0 = snapshot(tmp, "S1")
    press_play(L)
    check(L.eval('(realmplay.state())') == "new_game" and L.eval('CURRENT') == COOP, "Play: EMS points at the co-op save")
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    check(t is not None and t["realm"] == REALM and t["gen"] == "0" and t["own"] == "S1", "session log: Realm at generation 0")
    nw = world_files(b"newgame")
    for n in ("Level.sav", "General.sav", "Difficulties.sav"):
        write(os.path.join(saves(tmp), COOP, n), nw[n])
    L.execute('PLAYER = WORLD_PLAYER; CURRENT = "S1"')   # (a stale current save, as in experiment E8)
    L.execute('RTICK(16)')
    check(L.eval('LAST("claim")') is not None, "lease claimed after the first save")
    check(snapshot(tmp, "S1") == own0, "the new world never saved into the own save")
    L.eval('ANSWER("claim", "ok won 0")')
    L.execute('RTICK(1)')
    check(L.eval('(realmplay.state())') == "playing" and L.eval('HOSTED') == 1, "hosting the new Realm")
    up = L.eval('LAST("upload")')
    check(up is not None and up.endswith(" 1"), "generation 1 uploaded: %s" % up)
    staged = {n: read(os.path.join(rdir, "up", n)) for n in os.listdir(os.path.join(rdir, "up"))}
    coop_player = read(os.path.join(saves(tmp), COOP, "Player.sav"))
    check(staged.get("Level.sav") == nw["Level.sav"] and staged.get("starter_Player.sav") == coop_player,
          "the upload holds the new world + the starter character")
    check(read(os.path.join(rdir, "character", "Player.sav")) == coop_player, "creator's Realm character stored")


# The game's Save_Player as EMS holds it: one cached object per save name, a slot's file read back after a clear. The
# New Game page copies the settings actor's looks into the current name's object (SetupPlayerLooks, the Journal's
# fields go to the controller), and the player dresses from the current name's object (SetSexMesh).
LOOKS_FAKES = r'''
ASSET = {}
local function asset(p)
    ASSET[p] = ASSET[p] or { IsValid = function() return true end, GetAddress = function() return 1 end,
        GetFullName = function() return "StaticMesh " .. p end, path = p }
    return ASSET[p]
end
NO_OBJECT = { IsValid = function() return false end, GetAddress = function() return 0 end }
function CreateInvalidObject() return NO_OBJECT end
LOOK_FIELDS = { "Sex", "EyebrowsType", "HairType", "HairColor", "BeardType", "BeardColor", "SkinColor", "MouthType",
    "AccessoryType1", "AccessoryType2", "AccessoryType3" }
local function look_file(prefix)
    local o = { IsValid = function() return true end, GetAddress = function() return 2 end,
        GetFName = function() return { ToString = function() return "Save_Player_C_0" end } end,
        GetClass = function() return nil end }
    o.Sex = "Male"
    for i = 2, #LOOK_FIELDS do o[LOOK_FIELDS[i]] = asset("/Game/" .. prefix .. "/" .. LOOK_FIELDS[i]) end
    return o
end
PSAVE = {}
function PSAVE_OF(name)
    local k = name:lower()
    PSAVE[k] = PSAVE[k] or look_file(k == "s1" and "Own" or "Default")
    return PSAVE[k]
end
function LOOK_OF(o, f)
    local v = o[f]
    if f == "Sex" then return v end
    if v == nil or v == NO_OBJECT then return "none" end
    return v.path
end
CLEARED = {}
EMSLIB.GetCustomSave = function(_, ctx, cls) assert(ctx and cls, "world context and class"); return PSAVE_OF(CURRENT) end
EMSLIB.ResetCustomSave = function(_, ctx, o, how)
    CLEAR_CTX = ctx
    for k, v in pairs(PSAVE) do if v == o then PSAVE[k] = nil; CLEARED[#CLEARED + 1] = k .. ":" .. tostring(how) end end
end
EMSOBJ.CachedCustomSaves = { ForEach = function(_, fn)
    local all = {}
    for k, v in pairs(PSAVE) do all[#all + 1] = { k, v } end
    for _, e in ipairs(all) do
        fn({ get = function() return "playerinfo@cso@" .. e[1] end }, { get = function() return e[2] end })
    end
end }
NG = { IsValid = function() return true end, GetAddress = function() return 3 end,
    GetFullName = function() return "BP_NewGameSettings_C /Game/Menu.Menu:PersistentLevel.BP_NewGameSettings_C_0" end,
    Sex = { ToString = function() return "Female" end } }
for _, f in ipairs({ "EyebrowsMesh", "HairMesh", "HairColor", "BeardColor", "SkinColor", "MouthMesh", "Accessory2Mesh" }) do
    NG[f] = asset("/Game/Chosen/" .. f)
end
NG.BeardMesh, NG.Accessory1Mesh, NG.Accessory3Mesh = NO_OBJECT, NO_OBJECT, NO_OBJECT
GS_CDO = { IsValid = function() return true end, GetAddress = function() return 4 end,
    GetActorOfClass = function(_, ctx, cls) assert(ctx and cls); return NG end }
local find0 = StaticFindObject
function StaticFindObject(p)
    if p:find("Default__GameplayStatics", 1, true) then return GS_CDO end
    if p:find("BP_NewGameSettings", 1, true) or p:find("Save_Player", 1, true) then return asset(p) end
    if p:sub(1, 6) == "/Game/" and not p:find("/Game/UI/", 1, true) then
        if UNLOADED and UNLOADED[p] then return NO_OBJECT end
        return ASSET[p] or NO_OBJECT
    end
    return find0(p)
end
-- what the page's click runs on the game's side
function GAME_SETUP_LOOKS()
    local s = EMSLIB:GetCustomSave(NG, asset("/Game/Blueprints/Saves/Save_Player.Save_Player_C"), "", "")
    s.Sex = NG.Sex:ToString()
    s.EyebrowsType, s.HairType, s.HairColor = NG.EyebrowsMesh, NG.HairMesh, NG.HairColor
    s.BeardType, s.BeardColor, s.SkinColor = NG.BeardMesh, NG.BeardColor, NG.SkinColor
    s.MouthType = NG.MouthMesh
    s.AccessoryType1, s.AccessoryType2, s.AccessoryType3 = NG.Accessory1Mesh, NG.Accessory2Mesh, NG.Accessory3Mesh
end
-- the world's player: dresses from the current name's object when spawned and when asked to
DRESSED, WORN = 0, {}
function DRESS()
    DRESSED = DRESSED + 1
    local s = PSAVE_OF(CURRENT)
    for _, f in ipairs(LOOK_FIELDS) do WORN[f] = LOOK_OF(s, f) end
end
function CHOSEN(f)
    if f == "Sex" then return "Female" end
    if f == "BeardType" or f:find("AccessoryType[13]") then return "none" end
    local g = ({ EyebrowsType = "EyebrowsMesh", HairType = "HairMesh", MouthType = "MouthMesh", AccessoryType2 = "Accessory2Mesh" })[f] or f
    return "/Game/Chosen/" .. g
end
function WRONG_LOOKS(read)
    local bad = {}
    for _, f in ipairs(LOOK_FIELDS) do if read(f) ~= CHOSEN(f) then bad[#bad + 1] = f .. "=" .. tostring(read(f)) end end
    return table.concat(bad, " ")
end
function OWN_WRONG()
    local bad, s = {}, PSAVE_OF("S1")
    for _, f in ipairs(LOOK_FIELDS) do
        local want = f == "Sex" and "Male" or ("/Game/Own/" .. f)
        if LOOK_OF(s, f) ~= want then bad[#bad + 1] = f .. "=" .. tostring(LOOK_OF(s, f)) end
    end
    return table.concat(bad, " ")
end
'''


def looks_play(L, tmp, order, after_play=""):
    """CREATE up to the new world's save; order is whether the game's looks write runs before or after the mod's hook"""
    create_rt(L, tmp)
    L.execute(LOOKS_FAKES)
    L.execute('PSAVE_OF("S1")')   # (EMS holds the own save's object, as after playing in it)
    L.execute('MAIN_MENU(); WORLD_PLAYER = PLAYER; PLAYER = nil')
    L.execute('PAGE = { get = function() return { IsValid = function() return true end, GetAddress = function() return 5 end } end }')
    hook = 'for p, fn in pairs(HOOKS) do if p:find("PlayButton", 1, true) then fn(PAGE) end end'
    L.execute('GAME_SETUP_LOOKS(); ' + hook if order == "game first" else hook + '; GAME_SETUP_LOOKS()')
    check(L.eval('CURRENT') == COOP, "Play: EMS points at the co-op save (%s)" % order)
    if after_play:
        L.execute(after_play)
    L.execute('WORLD_PLAYER.SetSexMesh = function() DRESS() end; PLAYER = WORLD_PLAYER; DRESS(); DRESSED = 0')


def looks_kept(L, tmp, order):
    looks_play(L, tmp, order)
    bad = L.eval('WRONG_LOOKS(function(f) return LOOK_OF(PSAVE_OF(CURRENT), f) end)')
    check(bad == "", "the co-op save holds the chosen looks before the world starts: %s" % bad)
    check(L.eval('WRONG_LOOKS(function(f) return WORN[f] end)') == "", "so the spawned player wears them from the start")
    L.execute('RTICK(12)')
    check(L.eval('(realmplay.state())') == "capturing", "the first save started")
    check(L.eval('DRESSED') >= 1, "the player is dressed again before the first save")
    bad = L.eval('WRONG_LOOKS(function(f) return WORN[f] end)')
    check(bad == "", "the player wears the chosen looks: %s" % bad)
    bad = L.eval('OWN_WRONG()')
    check(bad == "", "the own save's character is untouched: %s" % bad)
    check(L.eval('CLEAR_CTX.GetAddress()') == 5, "the own save's object is cleared with the page as context (no world at the menu)")
    check(L.eval('CURRENT') == COOP, "still the co-op save")


@test
def realmplay_new_game_looks_game_writes_first(L, tmp):
    """CREATE: the character made on the New Game page is the one the Realm's world wears and saves, and the own save's
    character isn't touched, when the game's write ran before the mod's hook (the report's order, SUSPECTED; 2026-11-03 16:38)."""
    looks_kept(L, tmp, "game first")


@test
def realmplay_new_game_looks_hook_first(L, tmp):
    """The same when the mod's hook runs before the game's write."""
    looks_kept(L, tmp, "hook first")


@test
def realmplay_new_game_looks_survive_the_load(L, tmp):
    """The looks don't rest on EMS keeping the co-op object through the level load: dropped there, the settle writes them."""
    looks_play(L, tmp, "game first", 'PSAVE[string.lower(CURRENT)] = nil')
    bad = L.eval('WRONG_LOOKS(function(f) return WORN[f] end)')
    check(bad != "", "(the spawn wears the defaults here, as in the report)")
    L.execute('RTICK(12)')
    bad = L.eval('WRONG_LOOKS(function(f) return WORN[f] end)')
    check(bad == "", "the player wears the chosen looks after the settle: %s" % bad)
    bad = L.eval('WRONG_LOOKS(function(f) return LOOK_OF(PSAVE_OF(CURRENT), f) end)')
    check(bad == "", "and they are what the first save stores: %s" % bad)


@test
def realmplay_new_game_looks_part_missing(L, tmp):
    """An asset gone from memory leaves that field alone and doesn't stop the rest or the Realm (no load from our Lua, L-014)."""
    looks_play(L, tmp, "game first", 'PSAVE[string.lower(CURRENT)] = nil; UNLOADED = { ["/Game/Chosen/HairMesh"] = true }')
    L.execute('RTICK(12)')
    check(L.eval('(realmplay.state())') == "capturing", "the first save still started")
    check(L.eval('LOOK_OF(PSAVE_OF(CURRENT), "HairType")') == "/Game/Default/HairType", "the missing asset's field stays as it was")
    check(L.eval('LOOK_OF(PSAVE_OF(CURRENT), "MouthType")') == "/Game/Chosen/MouthMesh", "the other fields are written")
    check(L.eval('WORN.Sex') == "Female", "the player is still dressed")


@test
def realmplay_new_game_no_settings_actor(L, tmp):
    """No settings actor to read: the Realm is created as before, with nothing written and no dressing call."""
    create_rt(L, tmp)
    L.execute(LOOKS_FAKES)
    L.execute('NG = nil; GS_CDO.GetActorOfClass = function() return nil end')
    L.execute('PSAVE_OF("S1"); MAIN_MENU(); WORLD_PLAYER = PLAYER; PLAYER = nil')
    L.execute('PAGE = { get = function() return { IsValid = function() return true end, GetAddress = function() return 5 end } end }')
    L.execute('for p, fn in pairs(HOOKS) do if p:find("PlayButton", 1, true) then fn(PAGE) end end')
    check(L.eval('(realmplay.state())') == "new_game", "Play still starts the Realm's world")
    L.execute('WORLD_PLAYER.SetSexMesh = function() DRESS() end; PLAYER = WORLD_PLAYER')
    L.execute('RTICK(12)')
    check(L.eval('(realmplay.state())') == "capturing", "the first save still started")
    check(L.eval('DRESSED') == 0, "no dressing without looks to apply")


AUTO_FAKES = r'''
LEVELS, ASYNC, PRESSED_NEW = {}, nil, 0
GLOOPS, GLN = {}, 0
LoopAsync = nil
function ExecuteInGameThread(fn) fn() end
function LoopInGameThreadWithDelay(ms, fn)
    GLN = GLN + 1
    local h = GLN
    GLOOPS[h] = fn
    ASYNC = function() if GLOOPS[h] then fn() end; return GLOOPS[h] == nil end
    return h
end
function CancelDelayedAction(h) local had = GLOOPS[h] ~= nil; GLOOPS[h] = nil; return had end
function FName(s) return s end
local gi_load = GI.Event_LoadLevel
GI.Event_LoadLevel = function(self, l) LEVELS[#LEVELS + 1] = l; return gi_load(self, l) end
MENU_UP = false
MENU_W = { IsValid = function() return true end, IsInViewport = function() return MENU_UP end,
    BndEvt__Play_K2Node_ComponentBoundEvent_11_OnButtonClickedEvent__DelegateSignature = function() PRESSED_NEW = PRESSED_NEW + 1 end }
KEY_UP, KEY_RUN = false, nil
KEY_W = { IsValid = function() return true end, IsInViewport = function() return KEY_UP end,
    ExecuteUbergraph_PressAnyKeyWidget = function(_, at) KEY_RUN = at; KEY_UP = false; MENU_UP = true end }
-- (in-game the main menu from the game's start is still around, off the screen: it comes first)
STALE_MENU = { IsValid = function() return true end, IsInViewport = function() return false end }
local ffo, fao = FindFirstOf, FindAllOf
function FindFirstOf(c)
    if c == "MenuWidget_C" then return STALE_MENU end
    if c == "PressAnyKeyWidget_C" then return KEY_W end
    return ffo(c)
end
function FindAllOf(c) if c == "MenuWidget_C" then return { STALE_MENU, MENU_W } end return fao(c) end
function POLL(n) for _ = 1, n do if ASYNC and ASYNC() then ASYNC = nil end end end
'''


@test
def realmplay_create_takes_player_to_new_game(L, tmp):
    """CREATE goes to the main menu by itself after a moment, waits there until the menu is up, then presses NEW
    GAME once; CANCEL before leaving keeps the player in their world."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.preinit(CFG)')
    L.execute(REALM_FAKES, os.path.join(tmp, "SurrounDead"))
    L.execute(AUTO_FAKES)
    L.execute('HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = pre; return true end; '
              'session.on_main_menu = function(fn) MAIN_MENU = fn end')
    L.execute('realmplay.init(CFG)')
    L.execute('realmplay.create("Our Realm")')
    L.eval('ANSWER("create", "ok %s Our Realm")' % REALM)
    L.execute('RTICK(2)')
    check(L.eval('(realmplay.state())') == "armed" and L.eval('#LEVELS') == 0, "armed, still in the world for a moment (CANCEL)")
    L.execute('RTICK(6)')
    check(L.eval('LEVELS[1]') == "MainMenu", "then to the main menu: %s" % L.eval('LEVELS[1]'))
    L.execute('RTICK(6)')
    check(L.eval('#LEVELS') == 1, "only once")
    # (session.loading() stays true at the main menu in-game: no world player clears it)
    L.execute('MAIN_MENU(); PLAYER = nil; local real = session.loading; session.loading = function() return true end; UNLOAD = real')
    L.execute('POLL(20)')
    check(L.eval('PRESSED_NEW') == 0, "the menu isn't up yet: nothing pressed")
    L.execute('KEY_UP = true; POLL(4)')
    check(L.eval('KEY_RUN') is None, "PRESS ANY KEY just faded in: waits")
    L.execute('POLL(5)')
    check(L.eval('KEY_RUN') == 167, "then runs what a key press does (ubergraph 167): %s" % L.eval('KEY_RUN'))
    L.execute('POLL(5)')
    check(L.eval('PRESSED_NEW') == 0, "menu just came up: waits for its fade-in")
    L.execute('POLL(20)')
    check(L.eval('PRESSED_NEW') == 1 and L.eval('ASYNC') is None, "NEW GAME pressed once, polling stopped")
    check(L.eval('(realmplay.state())') == "armed", "still waiting for the New Game's PLAY")
    # CANCEL in the world before leaving
    L.execute('realmplay.cancel_create(); PLAYER = PC; session.loading = UNLOAD')
    L.execute('realmplay.create("Second")')
    L.eval('ANSWER("create", "ok %s Second")' % REALM)
    L.execute('RTICK(2); realmplay.cancel_create(); RTICK(10)')
    check(L.eval('#LEVELS') == 1 and L.eval('(realmplay.state())') == "idle", "CANCEL: stays in the world")


@test
def realmplay_create_cancelled_by_a_load(L, tmp):
    create_rt(L, tmp)
    L.execute('MAIN_MENU(); RTICK(1)')
    check(L.eval('(realmplay.state())') == "armed", "the world being left ticks once more: still armed (in-game bug)")
    # a save loaded from the menu: a new player of that world
    L.execute('PLAYER = setmetatable({ addr = 99, GetAddress = function() return 99 end }, { __index = PLAYER }); RTICK(2)')
    check(L.eval('(realmplay.state())') == "idle", "a save loaded instead of New Game: nothing made")
    check(not os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "no session log")


@test
def realm_starter_travels_and_is_used(L, tmp):
    """The starter character comes in the bundle (a damaged one is left out, not the world) and is a newcomer's first."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    sc = realm_character(b"starter")
    for n, d in world_files(b"w").items():
        write(os.path.join(rdir, "down", n), d)
    write(os.path.join(rdir, "down", "starter_Player.sav"), b"junk that is no save")
    check(L.eval('require("mirror.realm").accept_download(...)', REALM, 3) == 3, "a damaged starter doesn't sink the world")
    check(L.eval('require("mirror.realm").starter(...)', REALM) is None, "damaged starter left out")
    for n, d in sc.items():
        write(os.path.join(rdir, "down", "starter_" + n), d)
    L.eval('require("mirror.realm").accept_download(...)', REALM, 4)
    check(L.eval('require("mirror.realm").starter(...)', REALM) is not None, "starter kept with the world")
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.realm_guest(...); session.request_toggle(); TICK(6)', REALM)
    host_answers(L, world_files(b"realmhost"))
    L.execute('TICK(4)')
    check(snapshot(tmp, COOP).get("Player.sav") == sc["Player.sav"], "first visit: the starter character")


@test
def realm_add_to_realm_over_the_link(L, tmp):
    """ADD TO REALM: the host's bridge makes an invite code, it crosses the co-op link, the friend's bridge redeems it once."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute(REALM_FAKES, os.path.join(tmp, "SurrounDead"))
    L.execute('package.loaded["mirror.link"].peer_state = function() return "ok" end; realmplay.init(CFG)')
    L.execute('require("mirror.realmmembers").add(...)', REALM, "Our Realm")
    check(L.eval('LAST("invite")') is not None, "host asks its bridge for an invite code")
    L.eval('ANSWER("invite", "ok ABCDEFGHJKMNPQRS")')
    L.execute('RTICK(1)')
    sent = L.eval('BLOBS_OUT["realm_invite"]')
    check(sent == REALM + " ABCDEFGHJKMNPQRS Our Realm", "the code goes over the link: %s" % sent)
    L.execute('ROLE = "guest"; BLOBS_IN["realm_invite"] = BLOBS_OUT["realm_invite"]; RTICK(3)')
    check((L.eval('LAST("redeem")') or "").endswith(" redeem ABCDEFGHJKMNPQRS"), "the guest redeems it")
    L.eval('ANSWER("redeem", "ok %s Our Realm")' % REALM)
    L.execute('RTICK(3)')
    check(L.eval('note_has("member of the Realm Our Realm")') is True, "the guest is told")
    n = L.eval('(function() local n = 0 for _, s in ipairs(SENT) do if s:find(" redeem ", 1, true) then n = n + 1 end end return n end)()')
    check(n == 1, "redeemed once, not every poll (%d)" % n)


def realm_guest_session(L, tmp, character=None, home_bed=False):
    """own save S1, Realm member (with this stored Realm character or none), joins the Realm's host"""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    if home_bed:
        L.execute('PC.RespawnPointEnabled = true; PC.RespawnLoc = { Translation = { X = 100, Y = 200, Z = 300 }, '
                  'Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    if character:
        check(first(L.eval('require("mirror.realm").store_character(...)', REALM, lua_files(L, character))) is True,
              "Realm character stored before the visit")
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.realm_guest(...)', REALM)
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    before = snapshot(tmp, "S1")
    host_answers(L, world_files(b"realmhost"))
    L.execute('TICK(4)')
    return before, rdir


@test
def realm_character_held_after_an_empty_arrival(L, tmp):
    # K3YBOARD32 2026-10-29: the stored Realm character loaded without its inventory (EMS cache, DBG-20261028-001),
    # the mod gave it empty pockets, and the next saves wrote the empty character over the good one for good.
    # Held, the good one stays on disk and the next Realm load brings it back.
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    rc, empty = realm_character(b"member"), realm_character(b"empty")
    L.execute('rm = require("mirror.realm")')
    check(first(L.eval('rm.store_character(...)', REALM, lua_files(L, rc))) is True, "(setup) the good character is stored")
    L.eval('rm.hold_character(..., "arrived without its inventory")', REALM)
    r = L.eval('(function(...) local a, b = rm.store_character(...); return tostring(a) .. " " .. tostring(b) end)(...)',
               REALM, lua_files(L, empty))
    check(r == "true held", "held: storing reports done without writing (%s)" % r)
    with open(os.path.join(rdir, "character", "Player.sav"), "rb") as f:
        check(f.read() == rc["Player.sav"], "the good character is still on disk")
    check(os.path.exists(os.path.join(rdir, "character_hold.txt")), "the hold is a file (a restart keeps it)")
    L.execute('session.init(CFG, "guest", function() return true end); session.realm_guest(...)', REALM)
    L.execute('session.request_toggle(); TICK(6)')
    host_answers(L, world_files(b"realmhost"))
    L.execute('TICK(4)')
    check(L.eval('rm.character_held(...)', REALM) is False, "the next Realm join clears the hold")
    check(snapshot(tmp, COOP).get("Player.sav") == rc["Player.sav"], "...and plays the kept character, items and all")


@test
def realm_guest_plays_realm_character(L, tmp):
    """Joining a Realm's host: the co-op save gets my Realm character (never my own), leaving stores it in the Realm."""
    rc = realm_character(b"member")
    before, rdir = realm_guest_session(L, tmp, rc)
    coop = snapshot(tmp, COOP)
    check(L.eval('session.state()') == "joined", "joined (%s)" % L.eval('session.state()'))
    check(coop.get("Player.sav") == rc["Player.sav"] and coop.get("Player.sav") != before["Player.sav"],
          "co-op save holds the Realm character, not the own one")
    check(coop.get("Level.sav") == world_files(b"realmhost")["Level.sav"], "co-op save holds the host's world")
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    check(t is not None and t["realm"] == REALM and t["realm_role"] == "guest", "session log: Realm guest")
    check(L.eval('session.realm_joined()') == REALM, "session reports the Realm")
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    stored = read(os.path.join(rdir, "character", "Player.sav"))
    check(stored.startswith(b"EMSH Player.sav of " + COOP.encode()), "the played Realm character went back to the Realm store")
    check(snapshot(tmp, "S1") == before, "own save untouched by the Realm visit")
    check(L.eval('LOADS[#LOADS]') == "S1" and L.eval('session.state()') == "idle", "own save loaded, idle")
    check("Player.sav" not in snapshot(tmp, COOP), "co-op save emptied")
    # the next join is a normal one again (after the trip home)
    L.execute('TICK(30)')
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    host_answers(L)
    L.execute('TICK(4)')
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    check(t is not None and t["realm"] is None, "normal session log has no Realm")
    check(t is not None and snapshot(tmp, t["coop"]).get("Player.sav") == snapshot(tmp, "S1")["Player.sav"],
          "a later normal join carries the own character")


@test
def realm_guest_load_reads_the_realm_character_not_emss_cache(L, tmp):
    """Player report 2026-10-28: EMS caches a PlayerInfo for every slot folder at game start (an emptied co-op slot
    gets an empty one); a Realm join wrote the Realm character's PlayerInfo.sav and loaded the slot, the game took the
    cached empty one - 0 containers, empty pockets saved, and the empty character stored on leave."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    rc = realm_character(b"member")
    check(first(L.eval('require("mirror.realm").store_character(...)', REALM, lua_files(L, rc))) is True, "(setup) stored")
    L.execute('''
        local function save(name) return { name = name, IsValid = function() return true end } end
        local entries = { { k = "PlayerInfo@cso@S1", o = save("own") } }
        for i = 1, 8 do entries[#entries + 1] = { k = "PlayerInfo@cso@SurrounSync_Session_" .. i, o = save("coop" .. i) } end
        EMSOBJ.CachedCustomSaves = { ForEach = function(_, fn)
            for _, e in ipairs(entries) do fn(e.k, { get = function() return e.o end }) end
        end }
        RESETS = {}
        EMSLIB.ResetCustomSave = function(_, _, obj, kind) RESETS[#RESETS + 1] = { name = obj.name, kind = kind, loads = #LOADS } end''')
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.realm_guest(...)', REALM)
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    loads0 = L.eval('#LOADS')
    host_answers(L, world_files(b"realmhost"))
    L.execute('TICK(4)')
    t = first(L.eval('require("mirror.slotguard").log_read()'))
    coop = t and t["coop"]
    want = "coop" + coop.rsplit("_", 1)[1] if coop else None
    resets = [(L.eval('RESETS[%d].name' % i), L.eval('RESETS[%d].kind' % i), L.eval('RESETS[%d].loads' % i))
              for i in range(1, L.eval('#RESETS') + 1)]
    check(L.eval('#LOADS') > loads0 and L.eval('LOADS[#LOADS]') == coop, "(setup) the Realm's co-op save was loaded (%s)" % coop)
    check(resets == [(want, 1, loads0)],
          "only that co-op slot's cached PlayerInfo is dropped (ClearMemory), before its load: %s" % resets)


@test
def a_load_in_place_leaves_no_event_site_behind(L, tmp):
    """Kit 2026-12-29: the persistent level stays over a load, and with it the old world's event sites, settlement and
    quest camps - without their containers, which are saved actors and are removed. The shells piled up, and a guest took
    one for the host's camp: 7 of 17 without a crate. The load places all of them anew."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute(r"""
        HOOKS = {}
        local util = require("mirror.util")
        util.ensure_hook = function(p, pre) HOOKS[p] = pre; return true end
        local LEVEL_P = "/Game/Levels/PersistentLevel.PersistentLevel:PersistentLevel."
        function thing(name, x, level)
            ADDRS = (ADDRS or 100) + 1
            local a = { addr = ADDRS, at = { X = x, Y = 0, Z = 500 } }
            a.IsValid = function() return true end
            a.GetAddress = function() return a.addr end
            a.GetClass = function() return { IsValid = function() return true end,
                GetFName = function() return { ToString = function() return name end } end } end
            a.GetFullName = function() return name .. " " .. (level or LEVEL_P) .. name .. "_1" end
            a.K2_GetActorLocation = function() return a.at end
            a.K2_DestroyActor = function() a.gone = true; a.at = { X = 0, Y = 0, Z = 0 } end
            return a
        end
        CRATE, CAMP, OBS, TOWN, QUEST = thing("Container_X_C", 1000), thing("Prefab_AbandonedCamp_C", 1000),
            thing("Alternate_CoyotesObservatory_C", 2000), thing("Prefab_Settlement3_C", 3000), thing("Prefab_Quest_BanditCamp1_C", 4000)
        OTHER, TEMPLATE = thing("Prefab_AbandonedCamp_C", 5000, "/Game/Levels/Other.Other:PersistentLevel."), thing("Prefab_AbandonedCamp_C", 0)
        TEMPLATE.at.Z = 0
        FindAllOf = function(c)
            if c == "EMSObject" then return { EMSOBJ } end
            if c == "PrefabMaster_C" then return { CAMP, OBS, TOWN, QUEST, OTHER, TEMPLATE } end
            return {}
        end
        local find, cdo = StaticFindObject, util.cdo
        StaticFindObject = function(p) if p:find("EMSActorSaveInterface", 1, true) then return thing("EMSActorSaveInterface", 9) end return find(p) end
        util.cdo = function(p)
            if p:find("Default__GameplayStatics", 1, true) then
                return { IsValid = function() return true end,
                         GetAllActorsWithInterface = function(_, _, _, out) out[1] = { get = function() return CRATE end } end }
            end
            return cdo(p)
        end
    """)
    L.execute('session.init(CFG, "guest", function() return true end); for _, fn in ipairs(TICKS) do fn(0.5) end')
    L.execute(MENU_LOAD.replace('"MainMenu"', '"LongdownValley"'))
    check(L.eval('CRATE.gone') is True, "(control) the old world's saved actors are removed at the load")
    check(L.eval('CAMP.gone and OBS.gone and TOWN.gone and QUEST.gone') is True, "...and its event sites, settlement and quest camp as a whole")
    check(not L.eval('OTHER.gone') and not L.eval('TEMPLATE.gone'), "...no other level's, and no template at the world's origin")


@test
def load_runs_frames_after_animation_leaves_the_workers(L, tmp):
    """Report 2026-10-29 12:00:43 (ending a Realm while running): the cvars only stop new parallel animation tasks;
    destroying + loading in the same call waited for one already running in a hooked function -> deadlock on the Lua
    lock. The save name is set at once, the destroy + load LOAD_FRAMES frames later."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    n0 = L.eval('#LOADS')
    check(L.eval('session.load_slot("S1")') is True, "load_slot accepts the load")
    check(L.eval('CURRENT') == "S1", "the save name is set at once")
    check(L.eval('#LOADS') == n0, "no load in the same call")
    L.execute('TICK(1)')
    check(L.eval('#LOADS') == n0, "...nor the next frame")
    L.execute('TICK(1)')
    check(L.eval('#LOADS') == n0 + 1 and L.eval('LOADS[#LOADS]') == "S1", "the load runs 2 frames later")
    L.execute('TICK(3)')
    check(L.eval('#LOADS') == n0 + 1, "and only once")


@test
def save_before_a_pending_load_never_reaches_the_next_save(L, tmp):
    """Hardening 2026-10-28: load_slot sets the next save's name at once, the old world runs 2 more frames. A save then
    holds the OLD world (the co-op world, when leaving) and went into the next save - the own one. It goes to the
    scratch slot; the load still reads the slot it was asked for."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    before = snapshot(tmp, "S1")
    n0 = L.eval('#LOADS')
    L.execute('session.load_slot("S1"); require("mirror.save_guard").run_before_save(); PC:SaveGameToSlot()')
    check(snapshot(tmp, "S1") == before, "the own save is untouched by the old world's save")
    check(L.eval('CURRENT') == L.eval('CFG.phase2.coop_slot'), "the save went to the scratch slot (%s)" % L.eval('CURRENT'))
    L.execute('TICK(4)')
    check(L.eval('#LOADS') == n0 + 1 and L.eval('LOADS[#LOADS]') == "S1", "the load still runs, of S1")
    check(L.eval('CURRENT') == "S1", "and the game is pointed at S1 again (%s)" % L.eval('CURRENT'))


@test
def scratch_slot_is_ours_even_if_the_game_closes_before_a_tick(L, tmp):
    """kit 2026-10-30 12:17: a save sent to the scratch slot at the main menu (no tick: never adopted), then the game
    closed - every later start refused to empty it as 'a save SurrounSync didn't make'."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    os.makedirs(os.path.join(saves(tmp), "SurrounSync_Session"), exist_ok=True)   # (EMS makes the folder)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.load_slot("S1"); require("mirror.save_guard").run_before_save(); PC:SaveGameToSlot()')
    scratch = os.path.join(saves(tmp), "SurrounSync_Session")
    check(os.path.exists(os.path.join(scratch, "Player.sav")), "the save landed in the scratch slot")
    check(L.eval('require("mirror.slotguard").foreign("SurrounSync_Session")') is False, "and counts as ours, without a tick")
    L.eval('require("mirror.slotguard").purge("SurrounSync_Session")')
    check(not os.path.exists(os.path.join(scratch, "Player.sav")), "the next start's purge empties it")


@test
def emptied_session_saves_leave_no_folder_in_the_load_list(L, tmp):
    """Player report 2026-10-31: "session saved games" in the load list without ever playing co-op. The firewall's
    scratch slot was emptied after the load (and at the next start) but its folder stayed, so the game listed it."""
    make_slot(tmp, "S1")
    sd = saves(tmp)
    empty = os.path.join(sd, "SurrounSync_Session_3")
    os.makedirs(empty, exist_ok=True)                       # emptied by an earlier start, folder left behind
    old = os.path.join(sd, "SurrounSync_Session_2")         # a leftover co-op save of ours
    os.makedirs(old, exist_ok=True)
    for f, b in (("SurrounSync-coop.txt", b"x"), ("Player.sav", b"p" * 64), ("Level.sav", b"l" * 64)):
        open(os.path.join(old, f), "wb").write(b)
    odd = os.path.join(sd, "SurrounSync_Session_4")         # ours, emptied, but something else is in it
    os.makedirs(odd, exist_ok=True)
    open(os.path.join(odd, "notes.txt"), "wb").write(b"mine")
    foreign = os.path.join(sd, "SurrounSync_Session_5")     # co-op-named, not made by SurrounSync
    os.makedirs(foreign, exist_ok=True)
    open(os.path.join(foreign, "Player.sav"), "wb").write(b"f" * 64)
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    check(not os.path.exists(empty), "an empty co-op save folder is removed at the start")
    check(not os.path.exists(old), "a leftover co-op save of ours is emptied and its folder removed")
    check(os.path.exists(os.path.join(odd, "notes.txt")), "a folder still holding another file is kept, file and all")
    check(os.path.exists(os.path.join(foreign, "Player.sav")), "a co-op-named save SurrounSync didn't make is left alone")
    check(L.eval('require("mirror.slotguard").relist_due') is True, "the start's removals ask the game to read its save list again")
    L.execute('require("mirror.slotguard").relist_due = false')
    before = snapshot(tmp, "S1")
    L.execute('session.load_slot("S1"); require("mirror.save_guard").run_before_save(); PC:SaveGameToSlot()')
    scratch = os.path.join(sd, "SurrounSync_Session")
    check(os.path.exists(os.path.join(scratch, "Player.sav")), "a save during the load goes to the scratch slot")
    # game build 26730515: the load list is SD_GameInstance's own list, read from disk at the start and on SetAllSaveSlots
    L.execute('RELISTS = 0; GI = { IsValid = function() return true end, SetAllSaveSlots = function() RELISTS = RELISTS + 1 end }; '
              'FindFirstOf = function(c) if c == "SD_GameInstance_C" then return GI end end')
    L.execute('for i = 1, 10 do for _, fn in ipairs(TICKS) do fn(0.5) end; TICK(1) end')   # (the firewall's tick)
    check(not os.path.exists(scratch), "after the load the scratch save is emptied and its folder removed")
    check(L.eval('RELISTS') == 1, "...and the game reads its save list from disk again, once (%s)" % L.eval('RELISTS'))
    L.execute('for i = 1, 5 do for _, fn in ipairs(TICKS) do fn(0.5) end; TICK(1) end')
    check(L.eval('RELISTS') == 1, "no removal, no re-read")
    check(snapshot(tmp, "S1") == before and L.eval('CURRENT') == "S1", "the own save is untouched and current again")
    check(L.eval('(require("mirror.slotguard").remove_empty("S1"))') is None and os.path.isdir(os.path.join(sd, "S1")),
          "remove_empty refuses a save that isn't a co-op save")


@test
def realm_guest_first_visit_is_fresh(L, tmp):
    """No Realm character yet: the co-op save has none (the game makes one); leaving stores the new one."""
    before, rdir = realm_guest_session(L, tmp)
    check(L.eval('session.state()') == "joined", "joined (%s)" % L.eval('session.state()'))
    check("Player.sav" not in snapshot(tmp, COOP), "no character in the co-op save: fresh")
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    check(os.path.exists(os.path.join(rdir, "character", "Player.sav")), "the new Realm character is stored")
    check(snapshot(tmp, "S1") == before, "own save untouched")


@test
def realm_guest_crash_rescue(L, tmp):
    """A crash while visiting a Realm: the character is rescued into the Realm, the guest's world copy is not uploaded."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    guard(L, tmp)
    own0 = snapshot(tmp, "S1")
    log_write(L, step="joined", own="S1", coop=COOP, realm=REALM, realm_role="guest", own_stamp="x")
    L.eval('slotguard.build_realm(...)', COOP, lua_files(L, world_files(b"visit")), lua_files(L, realm_character(b"visitchar")))
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('CFG.realms.enabled = false')   # (rescued even with Realms off: the log would block joins)
    L.execute('realmplay.init(CFG)')
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    check(read(os.path.join(rdir, "character", "Player.sav")) == realm_character(b"visitchar")["Player.sav"], "Realm character rescued")
    check(not os.path.exists(os.path.join(rdir, "pending")), "the guest's world copy is never kept for upload")
    check(not os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "session log cleared")
    check(snapshot(tmp, "S1") == own0, "own save untouched")


@test
def realm_needs_an_unused_coop_slot(L, tmp):
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    n = L.eval('CFG.phase2.coop_slots or 1')
    names = [L.eval('session.next_coop_slot()') for _ in range(n)]
    check(all(names) and len(set(names)) == n, "each slot once: %s" % names)
    check(L.eval('session.next_coop_slot()') is None, "no reuse for a Realm (EMS keeps its cache)")


@test
def session_garbage_log_quarantined(L, tmp):
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"coop")
    session_rt(L, tmp)
    m = os.path.join(saves(tmp), "mirror_coop_session.txt")
    write(m, b"\x00garbage\x01")
    before = snapshot(tmp, "S1")
    L.execute('session.preinit(CFG)')
    closed = [f for f in os.listdir(saves(tmp)) if f.startswith("mirror_coop_session.txt.closed-")]
    bk = os.path.join(tmp, "SurrounDead", "Saved", "SurrounSyncBackups", COOP)
    rescued = os.path.isdir(bk) and any(os.path.exists(os.path.join(bk, d, "Player.sav")) for d in os.listdir(bk))
    check(snapshot(tmp, "S1") == before and not os.path.exists(m) and not os.path.exists(m + ".mirror-bad") and len(closed) == 1,
          "garbage session log: own save untouched, log archived (no longer blocks joins)")
    check(rescued, "...the co-op character it may have held is kept in Backups")
    check(not L.eval('require("mirror.slotguard").log_exists()'), "joining is possible again")


@test
def session_unfinishable_never_blocks_for_good(L, tmp):
    # the own save was renamed/deleted while a session was open: copying home can never work -> rescue, close
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"coop")
    session_rt(L, tmp)
    L.execute('local d = ... ; require("mirror.backups").configure{ saves_dir = d }; '
              'require("mirror.slotguard").configure{ saves_dir = d, coop_base = "SurrounSync_Session" }', saves(tmp))
    stamp = L.eval('require("mirror.slotguard").stamp("S1")')
    L.eval('require("mirror.slotguard").log_write(...)', L.table_from(
        {"step": "joined", "own": "S1", "coop": COOP, "own_stamp": stamp, "home": "1.0 2.0 3.0 4.0"}))
    shutil.move(os.path.join(saves(tmp), "S1"), os.path.join(saves(tmp), "S1renamed"))
    L.execute('session.preinit(CFG)')
    bk = os.path.join(tmp, "SurrounDead", "Saved", "SurrounSyncBackups", COOP)
    check(os.path.isdir(bk) and len(os.listdir(bk)) >= 1, "own save gone: the co-op character is kept in Backups")
    check(not L.eval('require("mirror.slotguard").log_exists()'), "...and the session no longer blocks joins")
    # a quarantine an older version left behind blocked every join for good
    m = os.path.join(saves(tmp), "mirror_coop_session.txt")
    write(m + ".mirror-bad", b"\x00old garbage")
    L.execute('session.preinit(CFG)')
    check(not os.path.exists(m + ".mirror-bad") and not L.eval('require("mirror.slotguard").log_exists()'),
          "an old .mirror-bad is closed at the next start")


@test
def session_restore_at_start(L, tmp):
    files = make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('local d = ... ; local b = require("mirror.backups"); b.configure{ saves_dir = d }; '
              'FOLDER = b.take{ slot = "S1", reason = "before joining" }; b.request_restore("S1", FOLDER)', saves(tmp))
    write(os.path.join(saves(tmp), "S1", "Player.sav"), EMSH + b"later")
    L.execute('session.preinit(CFG)')
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")) == files[os.path.join(saves(tmp), "S1", "Player.sav")],
          "a pending restore is applied at start")
    check(any(e["reason"] == "before restore" for e in listing(L, "S1"))
          and L.eval('require("mirror.backups").pending_restore()') is None
          and not os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "backed up first, request + log cleared")


def joined_and_played(L, tmp):
    joined_session(L, tmp)
    L.execute('TICK(1); GAME_SAVE(); TICK(3)')
    return read(os.path.join(saves(tmp), COOP, "Player.sav"))


@test
def exit_menu_load_of_own_save(L, tmp):
    coop_char = joined_and_played(L, tmp)
    loads = L.eval('#LOADS')
    L.execute('CURRENT = "S1"; for _, f in ipairs(NEW_PLAYER) do f() end; TICK(1)')
    check(L.eval('session.state()') == "idle" and not L.eval('session.in_world()') and L.eval('session.where()') != "joined",
          "loading the own save from the game menu ends the session at once (%s)" % L.eval('session.where()'))
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")) == coop_char, "the co-op character went home")
    check(L.eval('#LOADS') == loads, "no reload in the first frame of the new level (in-game it hung the game, 2026-10-16)")
    L.execute('SAVING = 4; TICK(3)')
    check(L.eval('#LOADS') == loads, "...nor while the game is still loading/saving")
    L.execute('TICK(8)')
    check(L.eval('#LOADS') == loads + 1 and L.eval('LOADS[#LOADS]') == "S1", "own save reloaded once the level has settled")
    check(L.eval('note_has(...)', "Bringing your co-op character home..."), "player told")


@test
def join_waits_for_the_trip_home(L, tmp):
    joined_session(L, tmp)
    L.execute('session.request_toggle(); TICK(4)')
    check(L.eval('session.state()') == "idle", "(setup) back home, trip home still pending")
    L.execute('session.request_toggle(); TICK(1)')
    L.execute('BLOBS_OUT["req"] = nil; TICK(2)')
    check(L.eval('BLOBS_OUT["req"]') is None, "no join request while the trip home is pending")
    L.execute('TICK(30)')
    check(L.eval('BLOBS_OUT["req"]') is not None, "the join goes ahead once the player is home")


@test
def trip_home_keeps_a_new_session_log(L, tmp):
    joined_session(L, tmp)
    L.execute('session.request_toggle(); TICK(4)')
    L.eval('require("mirror.slotguard").log_write(...)', L.table_from({"step": "building", "own": "S1", "coop": COOP, "own_stamp": "x"}))
    L.execute('TICK(30)')
    check(os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "finishing a trip home never deletes another session's log")


@test
def exit_caught_before_the_load(L, tmp):
    coop_char = joined_and_played(L, tmp)
    loads = L.eval('#LOADS')
    L.execute('CURRENT = "S1"; session.on_load_level()')
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")) == coop_char, "character copied home before the load starts")
    check(L.eval('session.state()') == "idle" and L.eval('session.where()') != "joined", "sync stopped")
    L.execute('for _, f in ipairs(NEW_PLAYER) do f() end; TICK(12)')
    check(L.eval('#LOADS') == loads, "no second load by the mod")
    L.execute('session.request_toggle(); TICK(1)')


@test
def exit_menu_load_of_other_save(L, tmp):
    coop_char = joined_and_played(L, tmp)
    make_slot(tmp, "S2")
    loads = L.eval('#LOADS')
    L.execute('CURRENT = "S2"; for _, f in ipairs(NEW_PLAYER) do f() end; TICK(1)')
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")) == coop_char and L.eval('#LOADS') == loads,
          "another save loaded: character copied into the own save, nothing reloaded")
    check(L.eval('note_has(...)', "Your co-op character was saved to S1."), "player told")
    check(not os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "session log cleared")


@test
def exit_seen_by_the_periodic_check(L, tmp):
    joined_and_played(L, tmp)
    L.execute('CURRENT = "S1"; TICK(3)')
    check(L.eval('session.state()') == "idle", "detected within a few ticks even without a new-player event")


@test
def exit_not_on_own_loads(L, tmp):
    joined_session(L, tmp)
    L.execute('for _, f in ipairs(NEW_PLAYER) do f() end; TICK(3)')
    check(L.eval('session.state()') == "joined", "the mod's own load of the co-op save is not an exit")


def host_state(L, s):
    L.execute('PS = ... ; session.set_peer_state(function() return PS end)', s)


@test
def hostgone_countdown_then_home(L, tmp):
    joined_session(L, tmp)
    L.execute('TICK(62)')   # (the trip finishes first: the fakes have no spot to teleport to, its note comes at 30 s)
    host_state(L, "gone")
    L.execute('LOGGED_NOTES = 0; TICK(1)')
    check(L.eval('note_has(...)', "Host's game closed. You go home with your character in 30 seconds."), "countdown message")
    check(L.eval('session.host_gone()') == 30, "host_gone() = seconds left (%s)" % L.eval('session.host_gone()'))
    L.execute('TICK(58)')
    check(L.eval('session.state()') == "joined", "still there at 29 s")
    check(L.eval('note_has(...)', "in 2 seconds."), "the live card counted down every second")
    # (every second was a WARN line: 29 per countdown in the 2026-10-30 log - audit F-07)
    check(L.eval('LOGGED_NOTES') == 1, "...but only its start goes to the log (%s logged)" % L.eval('LOGGED_NOTES'))
    L.execute('TICK(10)')
    check(L.eval('session.state()') == "idle" and L.eval('LOADS[#LOADS]') == "S1", "after 30 s the normal leave ran: home")


@test
def hostgone_card_goes_when_the_guest_leaves_another_way(L, tmp):
    # 2026-10-29: a friend's "Host's game closed ... in 5 seconds" card stayed on screen after the leave
    joined_session(L, tmp)
    L.execute('CLEARED = {}; package.loaded["mirror.notify"].clear = function(k) CLEARED[#CLEARED + 1] = k end')
    host_state(L, "gone")
    L.execute('TICK(50)')
    check(L.eval('session.host_gone()') == 5, "countdown at 5 s (%s)" % L.eval('session.host_gone()'))
    L.execute('session.request_toggle(); TICK(2)')
    check(L.eval('session.state()') != "joined", "the guest leaves (LEAVE)")
    check(any(k == "hostgone" for k in L.eval('CLEARED').values()), "...and the countdown card goes with the countdown")


@test
def hostgone_host_back_cancels(L, tmp):
    joined_session(L, tmp)
    host_state(L, "gone")
    L.execute('TICK(24)')
    host_state(L, "ok")
    L.execute('TICK(1)')
    check(L.eval('note_has(...)', "Host is back.") and L.eval('session.host_gone()') is None, "host back: countdown cancelled")
    L.execute('TICK(70)')
    check(L.eval('session.state()') == "joined", "and the guest stays")


@test
def hostgone_paused_and_wait(L, tmp):
    joined_session(L, tmp)
    host_state(L, "paused")
    L.execute('TICK(70)')
    # (user 2026-10-31: the host's name tag says it - no pop-up card)
    check(not L.eval('note_has(...)', "isn't responding") and L.eval('session.state()') == "joined"
          and L.eval('session.host_gone()') is None, "paused host: no card, no countdown")
    host_state(L, "gone")
    L.execute('TICK(2); session.wait_for_host(); TICK(70)')
    check(L.eval('session.state()') == "joined" and L.eval('session.host_gone()') is None, "Wait: no automatic leave")
    L.execute('session.go_home_now(); TICK(8)')
    check(L.eval('session.state()') == "idle", "Go home now leaves")


@test
def hostgone_host_in_the_game_menu(L, tmp):
    # player review 2026-10-31: the host's pause/settings menu read as "isn't responding" (away.lua: "menu")
    joined_session(L, tmp)
    host_state(L, "menu")
    L.execute('TICK(70)')
    check(not L.eval('note_has(...)', "game menu") and not L.eval('note_has(...)', "isn't responding"),
          "host in its menu: no card (its name tag says it)")
    check(L.eval('session.state()') == "joined" and L.eval('session.host_gone()') is None, "...and no countdown")
    host_state(L, "gone")
    L.execute('TICK(20)')
    check(L.eval('session.host_gone()') is not None, "(setup) host gone: the countdown runs")
    host_state(L, "menu")
    L.execute('TICK(2)')
    check(L.eval('session.host_gone()') is None, "a menu signal stops the countdown")
    L.execute('TICK(70)')
    check(L.eval('session.state()') == "joined", "...and the guest stays")
    host_state(L, "paused")
    L.execute('TICK(2)')
    check(not L.eval('note_has(...)', "isn't responding") and L.eval('session.host_gone()') is None,
          "the menu signal stops (frozen in its menu): paused again - no card, no countdown")
    host_state(L, "gone")
    L.execute('TICK(2); session.wait_for_host(); TICK(2)')
    host_state(L, "menu")
    L.execute('TICK(70)')
    check(L.eval('session.state()') == "joined" and L.eval('session.host_gone()') is None, "Wait stays a wait through a menu signal")
    L.execute('session.go_home_now(); TICK(8)')
    check(L.eval('session.state()') == "idle", "...and Go home now still leaves")


@test
def hostgone_countdown_runs_in_my_pause_menu(L, tmp):
    # user 2026-10-31: "when host crashed friend was still in my world in coop, it didnt kick him and he couldnt leave
    # becaus ethere was no leave button" - the host's bridge got "away menu" from him 5 s after the crash: his game sat
    # in its pause menu, which stops every game tick (the countdown ran on ticks only) and has no LEAVE CO-OP
    joined_session(L, tmp)
    L.execute(r'''
        RESUMED = 0
        PAUSE = { IsValid = function() return true end }
        HUD = { IsValid = function() return true end, PauseMenu = PAUSE,
                Client_PauseGame = function(self, on) if on == false then RESUMED = RESUMED + 1; self.PauseMenu = nil end end }
        local ffo = FindFirstOf
        function FindFirstOf(c) if c == "HUD_Game_C" then return HUD end return ffo(c) end
        -- (from a whole second: 30 - 19 times "1 s" of a clock at .37 was 11.0000000001, shown as 12, in 1 run of 5)
        REAL_CLOCK = os.clock; CLK = math.ceil(REAL_CLOCK()); os.clock = function() return CLK end
        function MENU(n) for _ = 1, n do CLK = CLK + 1; session.menu_tick() end end
    ''')
    try:
        host_state(L, "gone")
        L.execute('MENU(20)')
        left = L.eval('session.host_gone()')
        check(left is not None and left <= 11, "in the pause menu the countdown runs on (%s s left after 20 s)" % left)
        check(L.eval('note_has(...)', "Host's game closed. You go home with your character in"), "...with its card")
        check(L.eval('RESUMED') == 0 and L.eval('session.state()') == "joined", "...and the menu stays open meanwhile")
        L.execute('MENU(15)')
        check(L.eval('RESUMED') == 1, "at zero the pause menu closes, as its RESUME does (%s)" % L.eval('RESUMED'))
        L.execute('MENU(3)')
        check(L.eval('RESUMED') == 1, "...once")
        L.execute('TICK(10)')
        check(L.eval('session.state()') == "idle" and L.eval('LOADS[#LOADS]') == "S1", "the game runs again: the normal leave, home")
    finally:
        L.execute('os.clock = REAL_CLOCK')


@test
def menu_tick_counts_nothing_while_the_game_ticks(L, tmp):
    # (the menu watch runs only after 2 s without a tick; a tick in between starts its clock again - no double count)
    joined_session(L, tmp)
    L.execute('REAL_CLOCK = os.clock; CLK = REAL_CLOCK(); os.clock = function() return CLK end')
    try:
        host_state(L, "gone")
        L.execute('session.menu_tick(); TICK(2); CLK = CLK + 60; TICK(1); session.menu_tick()')
        check(L.eval('session.host_gone()') == 29, "60 s of play between: the menu tick adds nothing (%s)" % L.eval('session.host_gone()'))
    finally:
        L.execute('os.clock = REAL_CLOCK')


def settled(L, tmp):
    """joined, teleport next to the host done (in_world true)"""
    joined_session(L, tmp)
    L.execute('session.set_peer_locator(function() return { X = 1, Y = 2, Z = 3 } end); TICK(12)')
    check(L.eval('session.in_world()') is True, "(setup) joined and settled")


REFUSING_PLAYER = ('POS, TRIES = { X = 1, Y = 2, Z = 3 }, {}; '
                   'PLAYER.K2_GetActorLocation = function() return { X = POS.X, Y = POS.Y, Z = POS.Z } end; '
                   'PLAYER.K2_TeleportTo = function(_, l) TRIES[#TRIES + 1] = l; if REFUSE(l) then return false end; '
                   'POS = { X = l.X, Y = l.Y, Z = l.Z }; return true end')


@test
def join_place_exact_spot_refused(L, tmp):
    """DBG-20261101-006: K2_TeleportTo refuses the spot next to the host (the capsule overlaps the ground): the guest
    goes 1 m higher instead of staying where the load put it"""
    joined_session(L, tmp)
    L.execute(REFUSING_PLAYER + '; function REFUSE(l) return l.Z == 500050 end')
    L.execute('session.set_peer_locator(function() return { X = 300000, Y = 0, Z = 500000 } end); TICK(12)')
    check(L.eval('#TRIES') == 2 and L.eval('POS.Z') == 500150, "refused at the spot, placed 1 m higher (%s tries, Z %s)"
          % (L.eval('#TRIES'), L.eval('POS.Z')))
    check(L.eval('session.in_world()') is True and L.eval('log_has("INFO", "moved, 1 m higher")'),
          "joined next to the host, the log names the spot used")


@test
def join_place_all_refused(L, tmp):
    """every spot refused: 3 tries of the spot + 1 m higher + 3 rings of 8, logged as refused (not "undone"), then the
    join goes on without the placement"""
    joined_session(L, tmp)
    L.execute(REFUSING_PLAYER + '; function REFUSE() return true end')
    L.execute('session.set_peer_locator(function() return { X = 300000, Y = 0, Z = 500000 } end); TICK(20)')
    check(L.eval('#TRIES') == 3 * 26, "26 spots tried per try (%s)" % L.eval('#TRIES'))
    check(L.eval('log_has("INFO", "teleport refused")') and not L.eval('log_has("INFO", "teleport undone")')
          and L.eval('log_has("WARN", "didn\'t stick after 3 tries")'), "logged as refused, then given up")
    check(L.eval('POS.X') == 1 and L.eval('note_has("couldn\'t place you")') is True, "the guest stays put and is told")


@test
def checkpoint_debounce_and_interval(L, tmp):
    settled(L, tmp)
    s0 = L.eval('SAVES')
    L.execute('session.checkpoint("drop"); TICK(2); session.checkpoint("drop"); TICK(9)')
    check(L.eval('SAVES') == s0, "no save yet 4.5 s after the second hand-over")
    L.execute('TICK(2)')
    check(L.eval('SAVES') == s0 + 1, "one save 5 s after the last of two hand-overs")
    L.execute('TICK(6); session.checkpoint("loot"); TICK(16)')
    check(L.eval('SAVES') == s0 + 1, "a hand-over 3 s later waits for the 20 s minimum interval")
    L.execute('TICK(20)')
    check(L.eval('SAVES') == s0 + 2, "then saves, 20 s after the first")
    check(L.eval('CURRENT') == COOP, "a joined guest's checkpoint saves go into the co-op save")


@test
def checkpoint_postponed_and_off(L, tmp):
    settled(L, tmp)
    s0 = L.eval('SAVES')
    L.execute('PLAYER["PlayerDead?"] = true; session.checkpoint("drop"); TICK(40)')
    check(L.eval('SAVES') == s0, "no checkpoint save while dead")
    L.execute('PLAYER["PlayerDead?"] = false; TICK(2)')
    check(L.eval('SAVES') == s0 + 1, "it happens once alive again")
    L.execute('CFG.save.checkpoints = false; session.checkpoint("drop"); TICK(60)')
    check(L.eval('SAVES') == s0 + 1, "save.checkpoints = false: never")


@test
def page_picks_newest_five_and_pinned(L, tmp):
    make_slot(tmp, "S1")
    configure_backups(L, tmp)
    fixed_clock(L)
    names = []
    for i in range(9):
        bump(tmp, "S1", i); names.append(take(L, "S1"))
    got = L.eval('(function() local r = {} for i, e in ipairs(require("mirror.menu_backups").pick(require("mirror.backups").list("S1"))) do r[i] = e.folder end return r end)()')
    got = list(got.values())
    check(got == list(reversed(names[-5:])) + [names[0]], "newest 5, then the pinned first backup (%s)" % got)
    few = L.eval('#require("mirror.menu_backups").pick(require("mirror.backups").list("S1"), 20)')
    check(few == 9, "fewer than the limit: all of them, the pinned one not twice")


@test
def page_shows_two_character_copies_at_most(L, tmp):
    """A co-op evening's character copies don't push the save's own copies off the BACKUPS page."""
    def pick(build, n=5):
        return L.eval('(function() local list = {} ' + build + ' local r = {} '
                      'for i, e in ipairs(require("mirror.menu_backups").pick(list, ' + str(n) + ')) do r[i] = e.folder end '
                      'return table.concat(r, " ") end)()')
    got = pick('for i = 1, 4 do list[#list + 1] = { folder = "live" .. i, kind = "live" } end '
               'for i = 1, 6 do list[#list + 1] = { folder = "copy" .. i, kind = "full", pinned = i == 6 } end')
    check(got == "live1 live2 copy1 copy2 copy3 copy6", "the 2 newest character copies, the 3 newest copies, the pinned one (%s)" % got)
    got = pick('for i = 1, 8 do list[#list + 1] = { folder = "live" .. i, kind = "live" } end '
               'list[#list + 1] = { folder = "copy1", kind = "full", pinned = true }')
    check(got == "live1 live2 live3 live4 copy1", "few copies of the save: character copies fill the rows (%s)" % got)
    got = pick('list = { { folder = "c1", kind = "full" }, { folder = "l1", kind = "live" }, { folder = "c2", kind = "full" }, '
               '{ folder = "l2", kind = "live" }, { folder = "l3", kind = "live" }, { folder = "c3", kind = "full", pinned = true } }')
    check(got == "c1 l1 c2 l2 c3", "newest first as listed, the pinned one not twice (%s)" % got)


LIVE_TICK = '''function LIVE(n, dt)
    for _ = 1, n do TICK(1, dt or 0.5); require("mirror.charsnap").tick(dt or 0.5) end
end'''


def live_folders(L, slot="S1"):
    return [e for e in listing(L, slot) if e["kind"] == "live"]


@test
def backups_live_copies_have_their_own_pool(L, tmp):
    """Co-op character copies (kind live) are pruned in their own pool: a long co-op session never pushes the save's
    own copies out, the newest character copies stay, and the one a restore waits for is kept."""
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"coop", world=False)
    L.execute('local d = ... ; backups = require("mirror.backups"); '
              'backups.configure{ saves_dir = d, kept = 3, kept_live = 2, version = "0.7.0" }', saves(tmp))
    fixed_clock(L)
    full = []
    for i in range(4):
        bump(tmp, "S1", i); full.append(take(L, "S1"))
    live = []
    for i in range(5):
        write(os.path.join(saves(tmp), COOP, "Player.sav"), EMSH + b"coop char %d" % i)
        live.append(take(L, "S1", reason="co-op character, playing", kind="live", frm=COOP))
    lst = listing(L, "S1")
    kept_full = [e["folder"] for e in lst if e["kind"] == "full"]
    check(sorted(kept_full) == sorted(full), "every copy of the save is still there after 5 character copies (%s)" % kept_full)
    kept_live = [e["folder"] for e in lst if e["kind"] == "live"]
    check(kept_live == [live[4], live[3]], "the newest 2 character copies are kept, newest first (%s)" % kept_live)
    d = os.path.join(broot(tmp), "S1")
    on_disk = sorted(x for x in os.listdir(d) if os.path.isdir(os.path.join(d, x)))
    check(on_disk == sorted(kept_full + kept_live), "pruned character copies are gone from disk too (%s)" % on_disk)
    m = manifest_text(tmp, "S1", live[4])
    check("kind=live" in m and "pinned=0" in m and "file S1_SDQuests.sav" in m and "Level.sav" not in m,
          "a character copy: the player files + sidecars under the own save's names, no world, not pinned")
    L.eval('backups.request_restore(...)', "S1", live[3])
    write(os.path.join(saves(tmp), COOP, "Player.sav"), EMSH + b"coop char 5")
    take(L, "S1", reason="co-op character, playing", kind="live", frm=COOP)
    check(live[3] in [e["folder"] for e in listing(L, "S1")], "the character copy a restore waits for is never pruned")
    make_slot(tmp, "S2")
    s2 = take(L, "S2", reason="co-op character, leaving", kind="live", frm=COOP)
    check("pinned=0" in manifest_text(tmp, "S2", s2), "a character copy is never a save's pinned first copy")


@test
def session_keeps_coop_character_copies_while_joined(L, tmp):
    """Every few minutes while joined (save.live_backup_minutes), between saves, the co-op character goes into the own
    save's Backups; a twin of the newest copy is not made again, a save in progress is waited for."""
    joined_session(L, tmp)
    L.execute(LIVE_TICK)
    L.execute('CFG.save.live_backup_minutes = 0.05; require("mirror.charsnap").configure(CFG)')   # every 3 s
    own_player = read(os.path.join(saves(tmp), "S1", "Player.sav"))
    L.execute('GAME_SAVE(); SAVING = 1000000')
    L.execute('LIVE(20)')
    check(live_folders(L) == [], "nothing while the game saves (10 s of a save that runs on)")
    L.execute('SAVING = 0; LIVE(12)')
    lst = live_folders(L)
    coop_player = read(os.path.join(saves(tmp), COOP, "Player.sav"))
    check(len(lst) == 1 and lst[0]["reason"] == "co-op character, playing", "one copy once the save is done (%s)" % lst)
    bdir = os.path.join(broot(tmp), "S1", lst[0]["folder"] if lst else "?")
    check(os.path.isdir(bdir) and read(os.path.join(bdir, "Player.sav")) == coop_player
          and read(os.path.join(bdir, "S1_SDQuests.sav")) == read(os.path.join(saves(tmp), COOP + "_SDQuests.sav")),
          "it holds the co-op character as saved, its sidecars under the own save's names")
    L.execute('LIVE(30)')
    check(len(live_folders(L)) == 1, "the same character again: no second copy")
    L.execute('GAME_SAVE(); LIVE(30)')
    check(len(live_folders(L)) == 2, "a later save's character: a second copy (%d)" % len(live_folders(L)))
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")) == own_player, "the own save itself is not written while joined")
    L.execute('CFG.save.live_backup_minutes = 0; require("mirror.charsnap").configure(CFG); GAME_SAVE(); LIVE(30)')
    check(len(live_folders(L)) == 2, "live_backup_minutes = 0: no copies while playing")


@test
def session_leave_keeps_the_coop_character_in_backups(L, tmp):
    """Report 2026-12-14: a leave that went wrong lost the co-op character - the co-op save was emptied and no backup
    held it. Going home keeps it in Backups now, and a restore of that copy puts it back into the own save (only the
    character: the own world stays as it is)."""
    before = joined_session(L, tmp)
    L.execute('GAME_SAVE()')
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    home = snapshot(tmp, "S1")
    check(L.eval('session.state()') == "idle" and home["Player.sav"] != before["Player.sav"], "(setup) went home with the co-op character")
    lst = live_folders(L)
    check(len(lst) == 1 and lst[0]["reason"] == "co-op character, leaving", "going home kept the co-op character (%s)" % lst)
    bdir = os.path.join(broot(tmp), "S1", lst[0]["folder"] if lst else "?")
    check(os.path.isdir(bdir) and read(os.path.join(bdir, "Player.sav")) == home["Player.sav"], "...the one that went home")
    L.execute('TICK(30)')   # (moved home: the session log closes, a restore may run)
    check(L.eval('require("mirror.slotguard").log_read()') is None, "(setup) the session is closed")
    # the loss: the pre-join character written over it again
    write(os.path.join(saves(tmp), "S1", "Player.sav"), before["Player.sav"])
    write(os.path.join(saves(tmp), "S1_SDQuests.sav"), before["_SDQuests.sav"])
    lost = snapshot(tmp, "S1")
    r = L.eval('(function(...) return { require("mirror.slotguard").apply_restore(...) } end)(...)', "S1", lst[0]["folder"] if lst else "?")
    now = snapshot(tmp, "S1")
    check(r[1] is True and now["Player.sav"] == home["Player.sav"] and now["_SDQuests.sav"] == home["_SDQuests.sav"],
          "restoring that copy brings the co-op character back (%s)" % (r[2],))
    check(all(now[k] == lost[k] for k in ("Level.sav", "General.sav", "Difficulties.sav", "Slot.sav", "Thumb.sav")),
          "...and leaves the own world as it was")


@test
def restoring_a_coop_character_copy_puts_back_home_and_bed(L, tmp):
    """Sentinel R6: a co-op character copy stands in the friend's world, with the friend's bed while there. Restored
    as it was, the player came back there in the own world; the spot from before that join and the own bed come back
    with it now, as going home does."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute(REFUSING_PLAYER + '; REFUSE = function() return false end; POS = { X = 100, Y = 200, Z = 300 }')
    L.execute('PC.RespawnPointEnabled = true; PC.RespawnLoc = { Translation = { X = 100, Y = 200, Z = 300 }, '
              'Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.execute('session.set_peer_locator(function() return { X = 5000, Y = 6000, Z = 700 } end)')
    join_and_arrive(L)
    check(L.eval('session.in_world()') is True and bed_now(L) == HOST_BED and L.eval('POS.X') != 100,
          "(setup) joined, moved to the host, the host's bed (%s)" % bed_now(L))
    L.execute(LIVE_TICK)
    L.execute('CFG.save.live_backup_minutes = 0.05; require("mirror.charsnap").configure(CFG); GAME_SAVE(); LIVE(12)')
    lst = live_folders(L)
    check(len(lst) == 1 and lst[0]["reason"] == "co-op character, playing", "(setup) a copy while playing (%s)" % lst)
    folder = lst[0]["folder"] if lst else "?"
    m = manifest_text(tmp, "S1", folder) if lst else ""
    check("\nhome=100.0 200.0 300.0 10.0\n" in m and ("\nbed=" + HOME_BED + "\n") in m,
          "the copy notes the spot before the join and the own bed (%s)" % m.split("\nfile ")[0].replace("\n", " | "))
    L.execute('session.request_toggle()')
    L.execute('TICK(40)')
    check(L.eval('session.state()') == "idle" and L.eval('require("mirror.slotguard").log_read()') is None
          and "home|S1" not in beds_file(tmp), "(setup) home, the session closed, the own bed back on")
    # a later start: that copy restored; the character loads where it stood in the friend's world, the friend's bed on
    L.eval('require("mirror.backups").request_restore(...)', "S1", folder)
    L.execute('session.startup_restore()')
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")) == read(os.path.join(broot(tmp), "S1", folder, "Player.sav")),
          "the copy is restored")
    check(("home|S1=" + HOME_BED) in beds_file(tmp), "...the own bed is due again for the own world")
    L.execute('POS = { X = 5000, Y = 6000, Z = 700 }; PC.RespawnLoc = { Translation = { X = 5000, Y = 6000, Z = 700 }, '
              'Rotation = { X = 0, Y = 0, Z = 0, W = 1 } }')
    L.execute('local old = PLAYER; PLAYER = setmetatable({ addr = 8, GetAddress = function() return 8 end }, { __index = old }); '
              'CURRENT = "S1"; for _, fn in ipairs(NEW_PLAYER) do fn() end')
    L.execute('TICK(30)')
    pos = (L.eval('POS.X'), L.eval('POS.Y'), L.eval('POS.Z'))
    check(pos == (100, 200, 300), "the own world loaded: moved back to the spot from before that join (%s)" % (pos,))
    check(bed_now(L) == HOME_BED and "home|S1" not in beds_file(tmp), "...and the own bed is on again (%s)" % bed_now(L))
    full = [e for e in listing(L, "S1") if e["kind"] == "full"]
    check(full and "home=" not in manifest_text(tmp, "S1", full[-1]["folder"]), "a copy of the whole save notes neither")


@test
def realm_character_copies_while_playing(L, tmp):
    """A Realm character played in a co-op save goes into that Realm's Backups every few minutes (plain names, its
    own pool), never the own save's, and RESTORE takes such a copy like any Realm copy."""
    rdir = realm_rt(L, tmp)
    make_slot(tmp, COOP, tag=b"realm char", world=False)
    L.execute('slotguard = require("mirror.slotguard")')
    log_write(L, step="joined", own="S1", own_stamp="1234", coop=COOP, realm=REALM)
    L.execute('CURRENT = "' + COOP + '"; CFG.save.live_backup_minutes = 0.05; require("mirror.charsnap").configure(CFG)')
    L.execute('for _ = 1, 12 do require("mirror.charsnap").tick(0.5) end')
    lst = rb_list(L)
    check(len(lst) == 1 and lst[0]["kind"] == "live" and lst[0]["reason"] == "while playing",
          "one copy of the Realm character while playing (%s)" % lst)
    f = lst[0]["folder"] if lst else "?"
    bdir = os.path.join(broot(tmp), "SurrounSync Realms", REALM, f)
    got = sorted(os.listdir(bdir)) if os.path.isdir(bdir) else []
    check(got == sorted(["Player.sav", "PlayerInfo.sav", "_SDQuests.sav", "_SkillTree.sav", "backup.txt"]),
          "the character and its sidecars by plain name (%s)" % got)
    check(os.path.isdir(bdir) and read(os.path.join(bdir, "_SDQuests.sav")) == read(os.path.join(saves(tmp), COOP + "_SDQuests.sav")),
          "the sidecars come from the co-op save")
    check(listing(L, "S1") == [], "nothing in the own save's backups")
    rb_store(L, b"v1")
    store = '(function(id, files) return rm.store_character(id, files) end)'
    r = L.eval('(function(...) return { backups.restore_realm(...) } end)(...)', REALM, f, L.eval('rm.char_dir(...)', REALM), L.eval(store))
    check(r[1] is True and read(os.path.join(rdir, "character", "Player.sav")) == read(os.path.join(saves(tmp), COOP, "Player.sav")),
          "RESTORE makes it the Realm's character again (%s)" % (r[2],))


PLAYER_SET = ("Player.sav", "PlayerInfo.sav", "_SDQuests.sav", "_SkillTree.sav")


@test
def review_c1_copy_home_all_or_nothing(L, tmp):
    guard(L, tmp)
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"coop")
    log_write(L, step="leaving", own="S1", coop=COOP, own_stamp=L.eval('slotguard.stamp("S1")'))
    own0, coop0 = snapshot(tmp, "S1"), snapshot(tmp, COOP)
    L.execute('inject(0)'); L.eval('slotguard.copy_character_home(...)', COOP, "S1"); total = L.eval('CALLS'); L.execute('uninject()')
    bad = []
    for n in range(1, total + 1):
        for k, v in own0.items():
            write(os.path.join(saves(tmp), "S1", k) if not k.startswith("_") else os.path.join(saves(tmp), "S1" + k), v)
        for k in list(snapshot(tmp, "S1")):
            if k.endswith(".mirror-old") or k.endswith(".mirror-new"):
                os.remove(os.path.join(saves(tmp), "S1", k))
        L.execute('inject(...)', n, "fail")
        r = first(L.eval('slotguard.copy_character_home(...)', COOP, "S1"))
        L.execute('uninject()')
        now = snapshot(tmp, "S1")
        all_old = all(now.get(k) == own0[k] for k in PLAYER_SET)
        all_new = all(now.get(k) == coop0[k] for k in PLAYER_SET)
        if not (all_old or all_new) or (r == "copied" and not all_new) or (r is None and not all_old):
            bad.append("call %d -> %s old=%s new=%s" % (n, r, all_old, all_new))
    check(total > 10 and not bad, "copy home with any failing file call: the whole set old or the whole set new (%d calls) %s" % (total, bad[:2]))


@test
def review_c1_no_purge_while_log(L, tmp):
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"coop")
    session_rt(L, tmp)
    L.execute('local d = ... ; require("mirror.backups").configure{ saves_dir = d }; '
              'require("mirror.slotguard").configure{ saves_dir = d, coop_base = "SurrounSync_Session" }', saves(tmp))
    L.eval('require("mirror.slotguard").log_write(...)', L.table_from({"step": "leaving", "own": "S1", "coop": COOP,
                                                                        "own_stamp": L.eval('require("mirror.slotguard").stamp("S1")')}))
    L.execute('require("mirror.slotguard").copy_character_home = function() return nil, "locked" end')
    L.execute('session.preinit(CFG)')
    check(os.path.exists(os.path.join(saves(tmp), COOP, "Player.sav")), "copy failed at start: the co-op save is NOT emptied")
    check(os.path.exists(os.path.join(saves(tmp), "mirror_coop_session.txt")), "...and the session log stays for the next start")
    t2 = os.path.join(tmp, "b"); os.makedirs(t2)
    os.environ["LOCALAPPDATA"] = t2
    L2 = fresh(t2)
    make_slot(t2, "S1"); make_slot(t2, COOP, tag=b"coop")
    session_rt(L2, t2)
    write(os.path.join(saves(t2), "mirror_coop_session.txt"), b"\x00garbage")
    L2.execute('session.preinit(CFG)')
    check(os.path.exists(os.path.join(saves(t2), COOP, "Player.sav")), "garbage log: the co-op saves are left alone too")
    os.environ["LOCALAPPDATA"] = tmp


@test
def review_i1_no_duplicate_backups(L, tmp):
    make_slot(tmp, "S1")
    configure_backups(L, tmp)
    fixed_clock(L)
    a = take(L, "S1"); b = take(L, "S1", "before going home")
    check(a is not None and b == a and len(listing(L, "S1")) == 1, "an identical save isn't backed up twice (%s / %s)" % (a, b))
    make_slot(tmp, COOP, tag=b"coop")
    keep = take(L, "S1", "co-op character not applied", "character", COOP)
    for i in range(14):
        write(os.path.join(saves(tmp), "S1", "Slot.sav"), EMSH + b"save %d" % i)
        take(L, "S1", "before joining")
    check(any(e["folder"] == keep for e in listing(L, "S1")), "a 'co-op character not applied' backup is never pruned")


@test
def review_i2_failed_restore_retried(L, tmp):
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('local d = ... ; local b = require("mirror.backups"); b.configure{ saves_dir = d }; '
              'FOLDER = b.take{ slot = "S1", reason = "before joining" }; b.request_restore("S1", FOLDER)', saves(tmp))
    write(os.path.join(saves(tmp), "S1", "Player.sav"), EMSH + b"later")
    L.execute('local sg = require("mirror.slotguard"); local real = sg.apply_restore; '
              'sg.apply_restore = function() return nil, "locked", false end')
    L.execute('session.preinit(CFG)')
    check(L.eval('require("mirror.backups").pending_restore()') is not None, "an I/O failure keeps the restore request for the next start")
    check(read(os.path.join(saves(tmp), "S1", "Player.sav")) == EMSH + b"later", "and the save is unchanged")


@test
def review_i3_no_join_while_log(L, tmp):
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "guest", function() return true end)')
    L.eval('require("mirror.slotguard").log_write(...)', L.table_from({"step": "leaving", "own": "S1", "coop": COOP}))
    L.execute('session.request_toggle(); TICK(6)')
    check(L.eval('BLOBS_OUT["req"]') is None and L.eval('session.state()') == "idle", "an unfinished session blocks a new join")


@test
def review_i4_unreadable_stamp_is_a_retry(L, tmp):
    guard(L, tmp)
    make_slot(tmp, "S1")
    make_slot(tmp, COOP, tag=b"coop")
    log_write(L, step="leaving", own="S1", coop=COOP, own_stamp=L.eval('slotguard.stamp("S1")'))
    os.remove(os.path.join(saves(tmp), "S1", "Slot.sav"))
    r = first(L.eval('slotguard.copy_character_home(...)', COOP, "S1"))
    check(r is None, "own Slot.sav unreadable: retry later, not 'kept' (%s)" % r)


@test
def review_i5_countdown_keeps_going(L, tmp):
    joined_session(L, tmp)
    host_state(L, "gone")
    L.execute('TICK(10)')
    host_state(L, "unknown")
    L.execute('TICK(30)')
    host_state(L, "paused")
    L.execute('TICK(30)')
    check(L.eval('session.state()') == "idle", "once gone, only 'ok' stops the countdown (unknown/paused don't stall it)")


@test
def review_i6_host_checkpoints_only_with_guest(L, tmp):
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('session.init(CFG, "host", function() return true end); GUEST_IN = false; '
              'session.set_guest_in(function() return GUEST_IN end)')
    s0 = L.eval('SAVES')
    L.execute('session.checkpoint("drop"); TICK(30)')
    check(L.eval('SAVES') == s0, "host alone: no checkpoint saves")
    L.execute('GUEST_IN = true; session.checkpoint("drop"); TICK(30)')
    check(L.eval('SAVES') == s0 + 1, "host with a guest in its world: checkpoint save")


@test
def join_kind_must_match_the_hosts_world(L, tmp):
    # 2026-10-28: a co-op request still waiting when the friend opened a Realm was auto-accepted (Realm member)
    # and the guest walked into the Realm with its own character and gear. The guest says which join it is; the
    # host refuses the wrong kind before sending any world.
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('package.loaded["mirror.phase1"] = { stop = function() STOPPED = true end }')
    L.execute('session.init(CFG, "guest", function() return true end); session.request_toggle(); TICK(6)')
    req = L.eval('BLOBS_OUT["req"]') or ""
    check(req.startswith("join ") and req.endswith(" coop"), "a co-op join says so (%s)" % req)
    nonce = req.split(" ")[1]
    L.eval('(function(n) BLOBS_IN["joinwhy"] = n .. " realm"; BLOBS_IN["world"] = "fail " .. n end)(...)', nonce)
    L.execute('TICK(2)')
    check(L.eval('session.state()') == "idle" and L.eval('STOPPED') is True,
          "refused because the host plays a Realm: stays home and drops the link")
    check(L.eval('note_has(...)', "is playing a Realm right now"), "and is told to use the REALMS tab")

    L2 = fresh(tmp)
    session_rt(L2, tmp)
    L2.execute('HOSTING = 7; package.loaded["mirror.realmplay"] = { hosting_id = function() return HOSTING end, '
               'hosting = function() return HOSTING and "Camp" end }')
    L2.execute('session.init(CFG, "host", function() return true end)')
    L2.execute('BLOBS_IN["req"] = "join 100 coop"; TICK(1)')
    check(L2.eval('BLOBS_OUT["world"]') == "fail 100" and L2.eval('BLOBS_OUT["joinwhy"]') == "100 realm",
          "hosting a Realm: a co-op join is refused before any world is sent")
    L2.execute('BLOBS_OUT = {}; BLOBS_IN["req"] = "join 101 realm 7"; TICK(1)')
    check(L2.eval('BLOBS_OUT["world"]') is None and L2.eval('note_has(...)', "is joining Camp"),
          "a join to this Realm goes ahead")
    L2.execute('BLOBS_OUT = {}; HOSTING = nil; BLOBS_IN["req"] = "join 102 realm 7"; TICK(1)')
    check(L2.eval('BLOBS_OUT["joinwhy"]') == "102 notrealm", "a Realm join to a host not running that Realm is refused")
    L2.execute('BLOBS_OUT = {}; BLOBS_IN["req"] = "join 103"; TICK(1)')
    check(L2.eval('BLOBS_OUT["world"]') is None, "an older guest's plain co-op request still joins a co-op host")


@test
def join_refusals_are_answered_and_their_reason_waited_for(L, tmp):
    # audit 2026-11-10: the reason was read only in the tick the "fail" came (two blobs, no order between them: a
    # reason a moment later said "couldn't send their world"), and a stale request was dropped without an answer
    # (the guest waited the whole 120 s)
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('package.loaded["mirror.phase1"] = { stop = function() STOPPED = true end }')
    L.execute('session.init(CFG, "guest", function() return true end); session.request_toggle(); TICK(6)')
    nonce = (L.eval('BLOBS_OUT["req"]') or "").split(" ")[1]
    L.eval('(function(n) BLOBS_IN["world"] = "fail " .. n end)(...)', nonce)
    L.execute('TICK(1)')
    L.eval('(function(n) BLOBS_IN["joinwhy"] = n .. " realm" end)(...)', nonce)
    L.execute('TICK(2)')
    check(L.eval('session.state()') == "idle" and L.eval('note_has(...)', "is playing a Realm right now"),
          "the reason a moment after the refusal is still the one shown")
    check(not L.eval('note_has(...)', "couldn't send their world"), "...not 'couldn't send their world'")
    L.execute('session.request_toggle(); TICK(6)')
    nonce = (L.eval('BLOBS_OUT["req"]') or "").split(" ")[1]
    L.eval('(function(n) BLOBS_IN["joinwhy"] = n .. " stale"; BLOBS_IN["world"] = "fail " .. n end)(...)', nonce)
    L.execute('TICK(2)')
    check(L.eval('session.state()') == "idle" and L.eval('note_has(...)', "too old"), "the guest is told its request looked too old")

    L2 = fresh(tmp)
    session_rt(L2, tmp)
    L2.execute('package.loaded["mirror.link"].peer_age = function(s) return os.time() - s end')
    L2.execute('session.init(CFG, "host", function() return true end)')
    old = L2.eval('os.time()') - 1000
    L2.eval('(function(n) BLOBS_IN["req"] = "join " .. n .. " coop" end)(...)', old)
    L2.execute('TICK(1)')
    check(L2.eval('BLOBS_OUT["world"]') == "fail %d" % old and L2.eval('BLOBS_OUT["joinwhy"]') == "%d stale" % old,
          "a stale request is answered, with why (%s / %s)" % (L2.eval('BLOBS_OUT["world"]'), L2.eval('BLOBS_OUT["joinwhy"]')))


@test
def join_save_marks_reliable_ids(L, tmp):
    # T10 audit 2026-10-31 (R2 #2): the join cut was the request's wall-clock second, the save runs frames later,
    # and over Steam the guest's cut came ~3 s early - host messages already in the save were applied again. The
    # host notes each reliable channel's last id when the save starts; the guest hands them to the cut.
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('package.loaded["mirror.phase1"] = { stop = function() end }; EV = require("mirror.events"); CUTS = {}; '
              'package.loaded["mirror.link"].same_clock = function() return true end; '
              'local sc = EV.set_cut; EV.set_cut = function(t, m) CUTS[#CUTS + 1] = { t = t, m = m }; return sc(t, m) end')
    L.execute('session.init(CFG, "guest", function() return true end); session.request_toggle(); TICK(6)')
    nonce = (L.eval('BLOBS_OUT["req"]') or "").split(" ")[1]
    # the marks may come before the cut; then the cut takes them along
    L.eval('(function(n) BLOBS_IN["joinmarks"] = n .. "\\ntjoin 77 4" end)(...)', nonce)
    L.execute('TICK(1, 0.3)')
    check(L.eval('#CUTS') == 0, "marks alone set no cut")
    L.eval('(function(n) BLOBS_IN["joincut"] = n .. " " .. os.time() end)(...)', nonce)
    L.execute('TICK(1, 0.3)')
    check(L.eval('#CUTS') >= 1 and L.eval('CUTS[#CUTS].m') == "tjoin 77 4",
          "the guest's cut carries the host's save marks (%r)" % L.eval('CUTS[#CUTS] and CUTS[#CUTS].m'))
    L.execute('BLOBS_IN["joinmarks"] = "999\\ntjoin 77 9"; TICK(1, 0.3)')
    check(L.eval('CUTS[#CUTS].m') == "tjoin 77 4", "marks of another join are ignored")

    L2 = fresh(tmp)
    session_rt(L2, tmp)
    # (save_guard's firewall hooks the same function: keep every hook, the engine runs them all)
    L2.execute('HOOKS = {}; require("mirror.util").ensure_hook = function(p, pre) HOOKS[p] = HOOKS[p] or {}; '
               'HOOKS[p][tostring(pre)] = pre; return true end; '
               'EV = require("mirror.events"); CH = EV.reliable("tjoin"); for i = 1, 3 do CH:send("x") end; '
               'package.loaded["mirror.realmplay"] = { hosting_id = function() end, hosting = function() end }')
    L2.execute('session.init(CFG, "host", function() return true end); BLOBS_IN["req"] = "join 100 coop"; TICK(1); '
               'BLOBS_IN["req"] = nil')   # (the real link hands a blob over once)
    check(L2.eval('BLOBS_OUT["joincut"]') is not None, "the host took the join request")
    check(L2.eval('BLOBS_OUT["joinmarks"]') is None, "no marks before the join save starts")
    L2.execute('for _, fn in ipairs(TICKS) do fn(0.1) end')   # (the game tick sets up the save-start hook)
    L2.execute('CH:send("in save"); '
               'for _, f in pairs(HOOKS["/Game/Blueprints/BP_PlayerController.BP_PlayerController_C:SaveGameToSlot"]) do f() end; '
               'CH:send("after save"); TICK(1, 0.1)')
    m = L2.eval('BLOBS_OUT["joinmarks"]') or ""
    ids = {ln.split(" ")[0]: ln.split(" ")[2] for ln in m.split("\n")[1:] if ln.count(" ") == 2}
    check(m.startswith("100\n") and ids.get("tjoin") == "4",
          "the save's start notes 4 ids on tjoin, not the one sent after (%r)" % m)


@test
def join_save_marks_after_the_world(L, tmp):
    # the marks and the world are separate blobs: marks that come after the world are still taken while the guest
    # loads in (it holds the host's messages unread until then)
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    L.execute('package.loaded["mirror.phase1"] = { stop = function() end }; EV = require("mirror.events"); CUTS = {}; '
              'package.loaded["mirror.link"].same_clock = function() return true end; '
              'local sc = EV.set_cut; EV.set_cut = function(t, m) CUTS[#CUTS + 1] = { t = t, m = m }; return sc(t, m) end')
    L.execute('session.init(CFG, "guest", function() return true end); session.request_toggle(); TICK(6)')
    nonce = (L.eval('BLOBS_OUT["req"]') or "").split(" ")[1]
    L.eval('(function(n) BLOBS_IN["joincut"] = n .. " " .. os.time() end)(...)', nonce)
    host_answers(L)
    L.execute('TICK(4)')
    check(L.eval('session.state()') == "joined" and L.eval('session.joining()') is True,
          "joined and still loading in (%s)" % L.eval('session.state()'))
    check(L.eval('#CUTS') >= 1 and L.eval('CUTS[#CUTS].m') is None, "the cut came without marks")
    L.eval('(function(n) BLOBS_IN["joinmarks"] = n .. "\\ntjoin 77 4" end)(...)', nonce)
    L.execute('TICK(1, 0.3)')
    check(L.eval('CUTS[#CUTS].m') == "tjoin 77 4", "late marks are taken while loading in (%r)" % L.eval('CUTS[#CUTS].m'))


@test
def review_i7_leave_waits_for_respawn(L, tmp):
    joined_session(L, tmp)
    L.execute('PLAYER["PlayerDead?"] = true; session.request_toggle(); TICK(20)')
    check(L.eval('session.state()') == "joined", "dead: the leave waits")
    check(L.eval('note_has(...)', "once you respawn"), "player told")
    L.execute('PLAYER["PlayerDead?"] = false; TICK(30)')
    check(L.eval('session.state()') == "idle", "respawned: the leave happens")


@test
def notify_paced_deduped_keyed(L, tmp):
    L.execute(r'''
        SHOWN = {}
        function FText(s) return s end
        package.loaded["mirror.game"] = { player = function() return {
            IsValid = function() return true end,
            CreateNotificationUI = function(_, text, img, color, delay) SHOWN[#SHOWN + 1] = { text = text, delay = delay } end } end }
        notify = require("mirror.notify")
        notify.configure({})
        function RUN(s) for _ = 1, math.floor(s / 0.1 + 0.5) do notify.tick(0.1) end end
    ''')
    L.execute('T = notify._test; function N() return #T.cards() end; function C(i) return T.cards()[i] end')
    L.execute('notify.show("joined the host", "good"); notify.show("joined the host", "good"); RUN(0.1)')
    check(L.eval('N()') == 1 and L.eval('C(1).count') == 2, "the same message twice: one card, counted x2")
    check(L.eval('C(1).text') == "Joined the host", "first letter capitalized (%s)" % L.eval('C(1).text'))
    L.execute('RUN(30); T.reset(); for _, s in ipairs({ "a", "b", "c", "d", "e" }) do notify.show(s) end; RUN(0.1)')
    check(L.eval('N()') == 4 and L.eval('#T.waiting()') == 1, "four cards at once, the moment they happen; the fifth waits")
    L.execute('notify.show("e"); RUN(5.2)')
    check(L.eval('N()') == 1 and L.eval('C(1).text') == "E", "the fifth shows as soon as a card is free")
    check(L.eval('C(1).count') == 2, "...counted x2: it came again while it waited (kit: the repeat was lost)")
    L.execute('T.reset(); notify.show("x"); notify.show("home in 30 s", "bad", "cd", nil, { progress = 1, sticky = true }); '
              'notify.show("y"); notify.show("home in 25 s", "bad", "cd", nil, { progress = 0.8, sticky = true }); RUN(0.1)')
    check(L.eval('N()') == 3 and L.eval('C(2).text') == "Home in 25 s" and L.eval('C(2).progress') == 0.8,
          "a keyed message changes its card in place (same spot, new text and bar)")
    L.execute('RUN(20)')
    check(L.eval('N()') == 1 and L.eval('C(1).key') == "cd", "a sticky card stays while the others time out")
    L.execute('notify.show("they let you in", "good", "cd")')
    L.execute('notify.clear("cd", true)')
    check(L.eval('N()') == 1, "clear(key, only_sticky) leaves a card that shows how it ended")
    L.execute('notify.clear("cd")')
    check(L.eval('N()') == 0, "clear(key) takes it away")
    L.execute('T.reset(); for _, s in ipairs({ "a", "b", "c", "d" }) do notify.show(s) end; notify.show("disk full", "bad"); RUN(0.1)')
    check(L.eval('N()') == 4 and L.eval('C(4).text') == "Disk full" and L.eval('C(1).text') == "B",
          "a problem never waits behind info: the oldest info card makes room")
    L.execute('T.reset(); notify.show("bad thing", "bad"); notify.show("fine thing", "good"); RUN(0.1)')
    check(L.eval('C(1).till') > L.eval('C(2).till'), "problems stay on screen longer")
    check(L.eval('#notify.history()') >= 2 and L.eval('notify.history()[#notify.history()].text') == "Fine thing",
          "every message goes into the history")
    # user 2026-10-31: the message of the day's card goes after 25 s (it was sticky, 120 s)
    L.execute('T.reset(); notify.show("servers down tonight", "info", "motd", true, { secs = 25 }); RUN(24.5)')
    check(L.eval('N()') == 1, "a card with its own time (secs = 25) is still up at 24.5 s")
    L.execute('RUN(1.5)')
    check(L.eval('N()') == 0, "...and gone at 26 s")
    L.execute('T.reset(); for s = 30, 1, -1 do notify.show("home in " .. s, "bad", "cd") end; notify.show("other"); '
              'notify.show("home in 0", "bad", "cd")')
    check(L.eval('#notify.history()') == 2 and L.eval('notify.history()[2].text') == "Home in 0",
          "a live card's updates are one history entry, its newest state (a countdown isn't 30 lines)")
    # no cards here (the widget can't be built): the game's pop-up, one at a time, with the heading
    L.execute('T.reset(); SHOWN = {}; T.view.broken = true; notify.show("a"); notify.show("b"); RUN(0.1)')
    check(L.eval('#SHOWN') == 1 and L.eval('SHOWN[1].text') == "SURROUNSYNC: A", "fallback: the game's pop-up (%s)"
          % (L.eval('SHOWN[1] and SHOWN[1].text')))
    L.execute('RUN(2)')
    check(L.eval('#SHOWN') == 2, "...one after the other")


@test
def notify_old_cards_leave_the_screen(L, tmp):
    # kit 2026-10-29: after going home the guest's "Leaving ..." and mod-check cards stayed frozen on screen for good -
    # the load kept the old widget on screen and the cards were only forgotten, never taken off
    L.execute(r'''
        RESETS, REMOVED = {}, 0
        ModifierKey = ModifierKey or { CONTROL = 2 }
        local function obj(addr) return { IsValid = function() return true end, GetAddress = function() return addr end,
                                          RemoveFromParent = function() REMOVED = REMOVED + 1 end } end
        PC = obj(1)
        package.loaded["mirror.game"] = { player = function() return PC end, controller = function() return PC end,
            keybind = function() end, on_widgets_cleared = function() end, on_world_reset = function(fn) RESETS[#RESETS + 1] = fn end }
        notify = require("mirror.notify")
        notify.configure({}); notify.init()
        T = notify._test
        function RUN(s) for _ = 1, math.floor(s / 0.1 + 0.5) do notify.tick(0.1) end end
        T.view.w, T.view.built_for = obj(9), 1
    ''')
    L.execute('for _, fn in ipairs(RESETS) do fn() end')
    check(L.eval('REMOVED') == 1 and L.eval('T.view.w') is None, "a world reset takes the old cards off the screen")
    L.execute('T.view.w, T.view.built_for = { IsValid = function() return false end }, 1; for _, fn in ipairs(RESETS) do fn() end')
    check(L.eval('REMOVED') == 1, "...a widget already gone with its world is left alone")
    L.execute('T.view.w, T.view.built_for, T.view.broken = { IsValid = function() return true end, '
              'RemoveFromParent = function() REMOVED = REMOVED + 1 end }, 1, false; PC = { IsValid = function() return true end, '
              'GetAddress = function() return 2 end }; notify.show("after the load"); RUN(0.1)')
    check(L.eval('REMOVED') == 2, "a new player controller: the old widget goes before new cards are built")


@test
def util_callsite_tells_callers_apart(L, tmp):
    L.execute('''
        local util = require("mirror.util")
        local function register() local s = util.callsite(2); return s end   -- no tail call, as game.on_tick   -- like game.on_tick asking who called it
        SITE_A = register()
        SITE_B = register()
    ''')
    a, b = L.eval('SITE_A'), L.eval('SITE_B')
    check(a is not None and b is not None and a != b,
          "two registrations from two lines get two call sites (%s / %s) - else the second replaces the first" % (a, b))
    L.execute('''
        local real = pcall
        pcall = function(...) return real(...) end
        local util = require("mirror.util")
        local function register() local s = util.callsite(2); return s end   -- no tail call, as game.on_tick
        SITE_C = register()
        SITE_D = register()
        pcall = real
    ''')
    c, d = L.eval('SITE_C'), L.eval('SITE_D')
    check(c is not None and d is not None and c != d, "...whatever pcall looks like (%s / %s)" % (c, d))


LINK_CFG = '{ transport = "%s", netsim = { enabled = false }, steam = {}, save = { peer_gone_after = 15, file_link_gone_after = 45 } }'


@test
def link_peer_state_steam(L, tmp):
    d = os.path.join(tmp, "SurrounDead")
    os.makedirs(d, exist_ok=True)
    L.execute('link = require("mirror.link"); link.start_bridge = function() end; link.configure(%s); link.open("guest")'
              % (LINK_CFG % "steam"))

    def status(hb, game):
        write(os.path.join(d, "mirror_bridge_status_guest.txt"),
              ("bridge guest: me 1, peer Host (1001), last rx 0.1 s, pkts tx 1 rx 1, KB tx 0 rx 0, blobs tx 0 rx 0"
               " peer_hb %s peer_game %s at %d" % (hb, game, int(time.time()))).encode())
    status("0.5", "alive")
    check(L.eval('link.peer_state_now(0.2)') == "ok", "heartbeat fresh, poses fresh -> ok")
    check(L.eval('link.peer_state_now(12)') == "paused", "heartbeat fresh, no poses for 12 s -> paused (menu open)")
    status("16.0", "alive")
    check(L.eval('link.peer_state_now(16)') == "gone", "no heartbeat for 16 s -> gone")
    status("0.5", "gone")
    check(L.eval('link.peer_state_now(3)') == "gone", "the peer's connector says its game closed -> gone")
    status("-1.0", "?")
    check(L.eval('link.peer_state_now(3)') == "unknown", "no peer yet -> unknown")
    # (DBG-20261101-010: the bridge re-makes a lost host's link stamped as heard now, before any hello)
    status("0.0", "?")
    check(L.eval('link.peer_state_now(0.2)') == "unknown", "a new link with no hello yet -> unknown, not ok")


@test
def link_peer_state_file(L, tmp):
    L.execute('link = require("mirror.link"); link.configure(%s); link.open("guest")' % (LINK_CFG % "file"))
    check(L.eval('link.peer_state_now(5)') == "ok" and L.eval('link.peer_state_now(50)') == "gone",
          "file transport: gone after 45 s of silence")


# ---- Realm character backups (backups.take_realm / list_realm / restore_realm, the REALMS tab's BACKUPS) ----

def realm_rt(L, tmp, kept=None):
    """own save S1, backups + Realms set up (kept = how many copies a Realm keeps); returns the Realm's folder"""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    if kept:
        L.execute('CFG.save.backups_kept = ' + str(kept))
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('rm = require("mirror.realm"); backups = require("mirror.backups")')
    return os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)


def rb_store(L, tag):
    ch = realm_character(tag)
    check(first(L.eval('rm.store_character(...)', REALM, lua_files(L, ch))) is True, "(setup) Realm character %s stored" % tag.decode())
    return ch


def rb_take(L, reason="backed up by hand"):
    return first(L.eval('backups.take_realm(...)', REALM, L.eval('rm.char_dir(...)', REALM), reason))


def rb_list(L, rid=REALM):
    t = L.eval('backups.list_realm(...)', rid)
    return [dict(e.items()) for e in t.values()] if t else []


@test
def realm_backup_take_and_list(L, tmp):
    """BACK UP NOW / a safe point: the stored Realm character is copied byte-exact under its Realm id, apart from co-op's."""
    rdir = realm_rt(L, tmp)
    ch = rb_store(L, b"v0")
    folder = rb_take(L)
    bdir = os.path.join(broot(tmp), "SurrounSync Realms", REALM, folder or "?")
    got = sorted(os.listdir(bdir)) if os.path.isdir(bdir) else []
    check(got == ["PlayerInfo.sav", "Player.sav", "_SDQuests.sav", "_SkillTree.sav", "backup.txt"] or
          got == sorted(["Player.sav", "PlayerInfo.sav", "_SDQuests.sav", "_SkillTree.sav", "backup.txt"]),
          "the character's files and sidecars, by plain name, in the Realm's backup folder (%s)" % got)
    check(all(os.path.exists(os.path.join(bdir, n)) and read(os.path.join(bdir, n)) == d for n, d in ch.items()),
          "every file is a byte-exact copy of the stored character")
    m = read(os.path.join(bdir, "backup.txt")).decode()
    check("kind=realm" in m and "pinned=0" in m, "manifest: kind realm, nothing pinned (a Realm keeps its newest copies)")
    lst = rb_list(L)
    check(len(lst) == 1 and lst[0]["folder"] == folder and lst[0]["size"] == sum(len(d) for d in ch.values()) and lst[0]["reason"] == "backed up by hand",
          "list_realm: the copy with its reason and the size of all its files (%s)" % lst)
    check(rb_take(L) == folder and len(rb_list(L)) == 1, "the same character again makes no second copy")
    check(listing(L, "S1") == [] and listing(L, "SurrounSync Realms") == [] and listing(L, "SurrounSync Realms\\" + REALM) != [],
          "co-op's lists (the own save, the Realms folder name) don't show Realm copies; only the Realm's own key does")
    check(first(L.eval('backups.take_realm(...)', "7K2M9P4Q1Z", L.eval('rm.char_dir("7K2M9P4Q1Z")'), "x")) is None
          and not os.path.exists(os.path.join(broot(tmp), "SurrounSync Realms", "7K2M9P4Q1Z")),
          "a Realm without a character: nothing to keep, nothing created")
    check(first(L.eval('backups.take_realm(...)', "..\\x", rdir, "x")) is None, "a Realm id that is a path is refused")


@test
def realm_backup_keeps_newest_n(L, tmp):
    realm_rt(L, tmp, kept=3)
    folders = []
    for i in range(5):
        rb_store(L, b"v%d" % i)
        folders.append(rb_take(L, "backed up by hand"))
    lst = rb_list(L)
    check(len(lst) == 3 and [e["folder"] for e in lst] == folders[:1:-1], "newest 3 of 5 kept, newest first (%s)" % [e["folder"] for e in lst])
    d = os.path.join(broot(tmp), "SurrounSync Realms", REALM)
    on_disk = [x for x in os.listdir(d) if os.path.isdir(os.path.join(d, x))]
    check(sorted(on_disk) == sorted(e["folder"] for e in lst), "only the kept folders are on disk (%s)" % on_disk)
    check(not any(e["pinned"] for e in lst), "no copy is pinned")
    rb_store(L, b"other")
    L.eval('(function(id) rm.store_character(id, { ["Player.sav"] = "x" }) end)', "7K2M9P4Q1Z")
    check(len(rb_list(L, "7K2M9P4Q1Z")) == 0, "another Realm's copies are its own (none yet)")


@test
def realm_backup_restore(L, tmp):
    """RESTORE puts the copy back through the Realm's own store (backups.lua never writes the Realm folder), keeps the
    character it replaces, and refuses a damaged copy or a held character."""
    rdir = realm_rt(L, tmp)
    v1 = rb_store(L, b"v1")
    f1 = rb_take(L, "before opening")
    rb_store(L, b"v2")
    store = '(function(id, files) return rm.store_character(id, files) end)'
    r = L.eval('(function(...) return { backups.restore_realm(...) } end)(...)', REALM, f1, L.eval('rm.char_dir(...)', REALM), L.eval(store))
    check(r[1] is True, "restore reports done (%s)" % (r[2],))
    cdir = os.path.join(rdir, "character")
    check(all(read(os.path.join(cdir, n)) == d for n, d in v1.items()), "the character files are the backup's again")
    lst = rb_list(L)
    check(len(lst) == 2 and lst[0]["reason"] == "before restore", "the character it replaced was backed up first (%s)" % [e["reason"] for e in lst])
    before = read(os.path.join(broot(tmp), "SurrounSync Realms", REALM, lst[0]["folder"], "Player.sav"))
    check(before == realm_character(b"v2")["Player.sav"], "...and that copy is the v2 character")
    # a damaged copy is refused, the character stays
    bad = os.path.join(broot(tmp), "SurrounSync Realms", REALM, f1, "Player.sav")
    data = bytearray(read(bad)); data[-1] ^= 1; write(bad, bytes(data))
    rb_store(L, b"v3")
    r = L.eval('(function(...) return { backups.restore_realm(...) } end)(...)', REALM, f1, L.eval('rm.char_dir(...)', REALM), L.eval(store))
    check(r[1] is None and read(os.path.join(cdir, "Player.sav")) == realm_character(b"v3")["Player.sav"],
          "a copy that fails its checksum is refused, nothing replaced (%s)" % (r[2],))
    # a held character: the store would report done without writing - not a restore
    f2 = rb_take(L, "backed up by hand")
    rb_store(L, b"v4")
    L.eval('rm.hold_character(..., "arrived without its inventory")', REALM)
    r = L.eval('(function(...) return { backups.restore_realm(...) } end)(...)', REALM, f2, L.eval('rm.char_dir(...)', REALM), L.eval(store))
    check(r[1] is None and read(os.path.join(cdir, "Player.sav")) == realm_character(b"v4")["Player.sav"],
          "a held character is not reported as restored (%s)" % (r[2],))
    L.eval('rm.hold_character(..., nil)', REALM)
    r = L.eval('(function(...) return { backups.restore_realm(...) } end)(...)', REALM, f2, L.eval('rm.char_dir(...)', REALM), L.eval(store))
    check(r[1] is True and read(os.path.join(cdir, "Player.sav")) == realm_character(b"v3")["Player.sav"], "released, it restores")
    check(r[1] is True and not any(os.path.exists(x) for x in leftovers(os.path.join(cdir, "Player.sav"))), "no temp files left")
    check(first(L.eval('backups.restore_realm(...)', REALM, "no such folder", L.eval('rm.char_dir(...)', REALM), L.eval(store))) is None,
          "an unknown backup is refused")


@test
def realm_backup_guest_safe_points(L, tmp):
    """Joining a Realm backs up the character as it is; leaving stores the played one and backs that up."""
    rc = realm_character(b"member")
    before, rdir = realm_guest_session(L, tmp, rc)
    L.execute('backups = require("mirror.backups")')
    lst = rb_list(L)
    check(len(lst) == 1 and lst[0]["reason"] == "before joining", "join: a copy of the stored character (%s)" % [e["reason"] for e in lst])
    check(lst and read(os.path.join(broot(tmp), "SurrounSync Realms", REALM, lst[0]["folder"], "Player.sav")) == rc["Player.sav"],
          "...with the character as it was before the session")
    L.execute('session.request_toggle()')
    L.execute('TICK(6)')
    lst = rb_list(L)
    check(len(lst) == 3 and lst[0]["reason"] == "after leaving", "leave: a copy of the character that was stored (%s)" % [e["reason"] for e in lst])
    check(lst and read(os.path.join(broot(tmp), "SurrounSync Realms", REALM, lst[0]["folder"], "Player.sav"))
          == read(os.path.join(rdir, "character", "Player.sav")), "...the one the Realm holds now")
    check(len(lst) == 3 and lst[1]["reason"] == "on leaving" and lst[1]["kind"] == "live"
          and read(os.path.join(broot(tmp), "SurrounSync Realms", REALM, lst[1]["folder"], "Player.sav"))
          == read(os.path.join(rdir, "character", "Player.sav")), "...and a copy of the played one taken before it was stored")
    check(all(e["kind"] != "realm" for e in listing(L, "S1")), "the Realm copies are not in the own save's co-op list")


@test
def realm_backup_host_safe_points(L, tmp):
    """Opening a Realm backs up the stored character; the final upload when leaving backs up the one it stored."""
    stored = realm_character(b"keepme")
    rdir, _ = realm_host_loaded(L, tmp, stored)
    L.execute('backups = require("mirror.backups")')
    lst = rb_list(L)
    check(len(lst) == 1 and lst[0]["reason"] == "before opening" and
          read(os.path.join(broot(tmp), "SurrounSync Realms", REALM, lst[0]["folder"], "Player.sav")) == stored["Player.sav"],
          "open: a copy of the stored character (%s)" % [e["reason"] for e in lst])
    L.execute('RTICK(8)')
    check(L.eval('(realmplay.state())') == "playing", "(setup) playing (%s)" % L.eval('(realmplay.state())'))
    L.execute('realmplay.leave()')
    realm_home_load(L)
    L.execute('RTICK(6)')
    L.eval('ANSWER("upload", "ok 3 1234")')
    L.execute('RTICK(4)')
    lst = rb_list(L)
    now = read(os.path.join(rdir, "character", "Player.sav"))
    check(now != stored["Player.sav"], "(setup) the leave stored the played character")
    check(len(lst) == 3 and lst[0]["reason"] == "after leaving" and
          read(os.path.join(broot(tmp), "SurrounSync Realms", REALM, lst[0]["folder"], "Player.sav")) == now,
          "leave: a copy of the character it stored (%s)" % [e["reason"] for e in lst])
    check(len(lst) == 3 and lst[1]["reason"] == "on leaving" and lst[1]["kind"] == "live"
          and read(os.path.join(broot(tmp), "SurrounSync Realms", REALM, lst[1]["folder"], "Player.sav")) == now,
          "...and a copy of the played one, taken from the co-op save before the upload stored it")


@test
def realm_backup_before_crash_recovery(L, tmp):
    """The crash rescue replaces the stored character with the unfinished session's: the stored one is kept first."""
    make_slot(tmp, "S1")
    session_rt(L, tmp)
    guard(L, tmp)
    log_write(L, step="joined", own="S1", coop=COOP, realm=REALM, gen="5", own_stamp="x")
    L.eval('slotguard.build_realm(...)', COOP, lua_files(L, world_files(b"crash")), lua_files(L, realm_character(b"crashchar")))
    L.execute('session.preinit(CFG)')
    link_dir = os.path.join(tmp, "SurrounDead")
    L.execute(REALM_FAKES, link_dir)
    L.execute('rm = require("mirror.realm"); backups = require("mirror.backups")')
    old = rb_store(L, b"beforecrash")
    L.execute('realmplay.init(CFG)')
    rdir = os.path.join(link_dir, "Saved", "SurrounSyncRealms", REALM)
    check(read(os.path.join(rdir, "character", "Player.sav")) == realm_character(b"crashchar")["Player.sav"], "(setup) the crash was rescued")
    lst = rb_list(L)
    check(len(lst) == 1 and lst[0]["reason"] == "before crash recovery" and
          read(os.path.join(broot(tmp), "SurrounSync Realms", REALM, lst[0]["folder"], "Player.sav")) == old["Player.sav"],
          "the character stored before the rescue is kept (%s)" % [e["reason"] for e in lst])


def journal_runtime(can_restore=True):
    """The J handbook on stand-in widgets (test-journal-ui.py's runtime), the REALMS page on, with the Realm backup
    actions fed from BK and the CO-OP backups page recorded in BK_CALLS."""
    import re
    src = open(os.path.join(ROOT, "tools", "test-journal-ui.py"), encoding="utf-8").read()
    setup = re.search(r"SETUP = r'''(.*?)'''", src, re.S).group(1)
    for old, new in (("can_restore = function() return false end,", "can_restore = function() return CAN_RESTORE end,"),
                     ("local act = setmetatable", "act = setmetatable"),
                     ("refresh = function() end, handle", "refresh = function(s) BK_CALLS[#BK_CALLS + 1] = tostring(s) end, handle")):
        assert old in setup, "test-journal-ui.py's runtime changed: " + old
        setup = setup.replace(old, new)
    L = lua54.LuaRuntime()
    L.execute('REALMS_ON = true; BK_CALLS = {}; CAN_RESTORE = ' + ("true" if can_restore else "false"))
    L.execute(setup, SCRIPTS)
    L.execute('''BK = {}
        act.realm_backups = function(id) ACTS[#ACTS + 1] = { "realm_backups", id }; return BK[id] or {} end
        function UNDER(root, target)
            if root == target then return true end
            for _, k in ipairs(root.kids) do if UNDER(k, target) then return true end end
            return false
        end
        MODEL = { service = "on", free = true, rows = {
            { id = "4R5BJRNGWF", name = "Our Farm", info = "i", open = "OPEN" },
            { id = "7K2M9P4Q1Z", name = "Ann's Base", info = "i", open = "OPEN" } } }
        BK["4R5BJRNGWF"] = {
            { folder = "2026-10-31 14.02.11 after leaving", time = "2026-10-31 14:02:11", reason = "after leaving", size = 217000 },
            { folder = "2026-10-31 13.00.00 before opening", time = "2026-10-31 13:00:00", reason = "before opening", size = 2048 } }
        BK["7K2M9P4Q1Z"] = { { folder = "2026-10-30 09.00.00 before joining", time = "2026-10-30 09:00:00", reason = "before joining", size = 5000 } }
        TICK(1)
        PLAYER["JournalOpen?"] = true
        TICK(1)
        for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "REALMS" then REALMS_TAB = o end end
        -- the REALMS page's icons: its gear, then the chest (the character backups)
        function RCHEST()
            local n, rc = 0, BOX("RealmsCanvas")
            for _, o in ipairs(ALL) do
                if o.wname and o.wname:find("SurrounSync_IconButton_", 1, true) == 1 and UNDER(rc, o) then
                    n = n + 1
                    if n == 2 then return o end
                end
            end
        end''')
    return L


def jerrors(L):
    return [l for l in L.eval('LOG').values() if l.startswith("WARN") or l.startswith("ERROR")]


@test
def realm_backup_tab_is_last_and_apart(L, tmp):
    """The REALMS page's backups open from its chest icon, no tab (a third tab ran off the handbook, user 2026-11-01);
    the Realm backup controls are on that page only, and none of the CO-OP page's are on it."""
    L = journal_runtime()
    check(jerrors(L) == [], "the handbook builds without warnings: %s" % jerrors(L))
    tabs = list(L.eval('require("mirror.journal_tab").realm_tabs()').values())
    check(tabs == ["main", "servers"], "the REALMS page's tabs: no BACKUPS tab (%s)" % tabs)
    L.execute('CLICK(REALMS_TAB); TICK(6)')
    rc = 'BOX("RealmsCanvas")'
    check(L.eval('%s ~= nil and RCHEST() ~= nil and SHOWN(RCHEST())' % rc) is True, "(setup) the REALMS page shows its chest icon")
    check(L.eval('BUTTON("BACKUPS", 2) == nil and not UNDER(%s, BUTTON("BACKUPS", 1))' % rc) is True,
          "the only BACKUPS tab is the CO-OP page's, not on the REALMS canvas")
    L.execute('CLICK(RCHEST()); TICK(6)')
    realm_only = ["BACK UP NOW", "PREV REALM", "NEXT REALM", "NEWER", "OLDER"]
    for label in realm_only:
        check(L.eval('BUTTON("%s") ~= nil and UNDER(%s, BUTTON("%s"))' % (label, rc, label)) is True,
              "%s is on the REALMS page" % label)
    check(L.eval('(function() for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "RESTORE" '
                 'and not UNDER(%s, o) then return true end end return false end)()' % rc) is False,
          "every RESTORE button is on the REALMS page (the CO-OP page builds its own through menu_backups, not here)")
    check(L.eval('TEXT_SHOWN("CHARACTER BACKUPS")') is True, "the Realm page is titled CHARACTER BACKUPS")
    for label in ("FRIENDS", "HOST A GAME", "LEAVE CO-OP", "STOP HOSTING", "GO HOME NOW"):
        check(L.eval('BUTTON("%s") ~= nil and not UNDER(%s, BUTTON("%s"))' % (label, rc, label)) is True,
              "co-op's %s is not on the REALMS page" % label)
    src = open(os.path.join(SCRIPTS, "mirror", "menu_backups.lua"), encoding="utf-8").read().lower()
    check("realm" not in src, "the CO-OP backups page's code has no Realm in it")
    check(L.eval('#BK_CALLS') == 0, "opening the REALMS page never asks the CO-OP backups page for anything")


@test
def realm_tab_labels_above_the_front_folder(L, tmp):
    """Both REALMS tab names show whichever tab is open: each label's layer is above the front folder's, not level with
    it (user 2026-11-03: "the new realm tabs text is gone and vise versa"; the CO-OP page's tabs never lost theirs)."""
    L = journal_runtime()
    L.execute('CLICK(REALMS_TAB); TICK(6)')
    L.execute('''function Z(o) return o and o.slot_ and o.slot_.props.SetZOrder and o.slot_.props.SetZOrder[1] end
        function FOLDER_Z()
            local top = -99
            for _, o in ipairs(ALL) do
                local n = tostring(o.wname)
                if n:find("RealmActiveQuests", 1, true) or n:find("RealmCompletedQuests", 1, true) then top = math.max(top, Z(o) or -99) end
            end
            return top
        end''')
    for tab in ("NEW REALM", "SERVERS"):
        L.execute('CLICK(BUTTON("%s")); TICK(6)' % tab)
        front = L.eval('FOLDER_Z()')
        check(front == 2, "(setup) %s open: the front folder is on layer 2 (%s)" % (tab, front))
        for label in ("NEW REALM", "SERVERS"):
            z = L.eval('Z(BUTTON("%s"))' % label)
            check(z is not None and z > front, "%s open: the %s label's layer %s is above it" % (tab, label, z))


@test
def realm_servers_tab_lists_and_joins(L, tmp):
    """SERVERS (user 2026-11-01): Name | Players | Ping | Locked/Open with JOIN per public Realm, a password box for a
    locked one, and the owner's switch to put a Realm on the list."""
    L = journal_runtime()
    L.execute('''MODEL.servers_at = os.time() - 5
        MODEL.servers = {
            { id = "AAAAAAAAAA", live = true, locked = false, players = 2, max = 4, ping = 38, mine = false, name = "Open World" },
            { id = "BBBBBBBBBB", live = true, locked = true, players = 1, max = 4, mine = false, name = "Locked World" },
            { id = "CCCCCCCCCC", live = false, locked = false, players = 0, max = 0, mine = false, name = "Quiet World" },
            { id = "DDDDDDDDDD", live = true, locked = false, players = 4, max = 4, ping = 90, mine = false, name = "Full World" },
            { id = "EEEEEEEEEE", live = true, locked = false, players = 1, max = 4, ping = 12, mine = false, name = "Fifth World" } }
        MODEL.rows[1].owner, MODEL.rows[1].remove, MODEL.rows[1].listed = true, "DELETE", false
        function IN(box, label, nth)
            local n = 0
            for _, o in ipairs(ALL) do
                if o.cls == "/Script/UMG.Button" and LABEL(o) == label and UNDER(box, o) then
                    n = n + 1
                    if n == (nth or 1) then return o end
                end
            end
        end''')
    L.execute('CLICK(REALMS_TAB); TICK(6); SV = BOX("RealmServers")')
    check(jerrors(L) == [], "the handbook builds without warnings: %s" % jerrors(L))
    check(L.eval('SV ~= nil and SHOWN(SV)') is False, "SERVERS is closed at first")
    L.execute('CLICK(BUTTON("SERVERS")); TICK(6)')
    check(L.eval('SHOWN(SV)') is True and L.eval('SHOWN(BOX("RealmNew"))') is False and L.eval('SHOWN(BOX("RealmBackups"))') is False,
          "SERVERS opens its page, the others close")
    # (forced: the tab's own refresh then asks too, unforced, so LAST_ACT is that one)
    check(L.eval('COUNT("realm_browse", true)') == 1, "opening it asks for the list at once (forced)")
    L.execute('SV_AT = MODEL.servers_at; MODEL.servers_at = nil; TICK(6)')
    check(L.eval('TEXT_SHOWN("Getting the list...")') is True, "no list yet: it says it's coming")
    L.execute('MODEL.servers_failed = "The server list is not on."; TICK(6)')
    check(L.eval('TEXT_SHOWN("The server list is not on.")') is True and L.eval('TEXT_SHOWN("Getting the list...")') is False,
          "the browse failed: the tab says why instead of waiting for ever")
    L.execute('MODEL.servers_failed = nil; MODEL.servers_at = SV_AT; TICK(6)')
    for s in ("Open World", "2/4", "38 ms", "LOCKED", "Quiet World", "Full World"):
        check(L.eval('TEXT_SHOWN("%s")' % s) is True, "the list shows %s" % s)
    check(L.eval('TEXT_SHOWN("Fifth World")') is False, "4 rows a page: the fifth is on page 2")
    joins = L.eval('(function() local n = 0 for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "JOIN" '
                   'and UNDER(SV, o) and SHOWN(o) then n = n + 1 end end return n end)()')
    check(joins == 2, "JOIN only on the played, not-full Realms (open + locked): %s" % joins)
    L.execute('CLICK(IN(SV, "JOIN", 1)); TICK(2)')
    a = L.eval('LAST_ACT("realm_join_public")')
    check(a is not None and a[2] == "AAAAAAAAAA" and a[3] == "" and a[4] == "Open World", "JOIN on an open one: no password")
    L.execute('BOX("RealmJoinPassword").typed = "let me in"; CLICK(IN(SV, "JOIN", 2)); TICK(2)')
    a = L.eval('LAST_ACT("realm_join_public")')
    check(a is not None and a[2] == "BBBBBBBBBB" and a[3] == "let me in", "JOIN on a locked one sends the password box's text")
    L.execute('CLICK(IN(SV, "NEXT >")); TICK(6)')
    check(L.eval('TEXT_SHOWN("Fifth World")') is True, "NEXT shows page 2")
    # the owner's switch: Our Farm (owner) is the only Realm of mine it offers
    check(L.eval('TEXT_SHOWN("Our Farm")') is True and L.eval('SHOWN(IN(SV, "TAKE OFF"))') is False, "my Realm, not on the list: no TAKE OFF")
    L.execute('BOX("RealmListPassword").typed = "secret"; CLICK(IN(SV, "PUT ON LIST")); TICK(2)')
    a = L.eval('LAST_ACT("realm_set_public")')
    check(a is not None and a[2] == "4R5BJRNGWF" and a[3] is True and a[4] == "secret", "PUT ON LIST with a password locks it")
    L.execute('MODEL.rows[1].listed = true; TICK(6)')
    check(L.eval('IN(SV, "CHANGE") ~= nil and SHOWN(IN(SV, "TAKE OFF"))') is True, "listed: CHANGE and TAKE OFF")
    L.execute('CLICK(IN(SV, "TAKE OFF")); TICK(2)')
    a = L.eval('LAST_ACT("realm_set_public")')
    check(a is not None and a[3] is False and a[4] == "", "TAKE OFF sends no password")
    # (back to page 1: the stand-in SHOWN doesn't look at the row, and page 2 hides rows, not their buttons)
    L.execute('CLICK(IN(SV, "< PREV")); MODEL.free = false; TICK(6)')
    joins = L.eval('(function() local n = 0 for _, o in ipairs(ALL) do if o.cls == "/Script/UMG.Button" and LABEL(o) == "JOIN" '
                   'and UNDER(SV, o) and SHOWN(o) then n = n + 1 end end return n end)()')
    check(joins == 0, "no JOIN while a Realm or co-op game is open: %s" % joins)
    check(jerrors(L) == [], "no warnings while using it: %s" % jerrors(L))


@test
def realm_backup_tab_lists_and_acts(L, tmp):
    L = journal_runtime()
    L.execute('CLICK(REALMS_TAB); TICK(6)')
    L.execute('RB = BOX("RealmBackups")')
    check(L.eval('SHOWN(RB)') is False and L.eval('SHOWN(BOX("RealmNew"))') is True, "the first tab is open at first")
    L.execute('CLICK(RCHEST()); TICK(6)')
    check(L.eval('SHOWN(RB)') is True and L.eval('SHOWN(BOX("RealmNew"))') is False, "the chest opens the backups, closes the first tab's page")
    check(L.eval('COUNT("realm_backups", "4R5BJRNGWF")') >= 1, "it lists the first Realm's copies")
    check(L.eval('TEXT_SHOWN("10-31 14:02   after leaving   212 KB")') is True and L.eval('TEXT_SHOWN("10-31 13:00   before opening   2 KB")') is True,
          "each copy shows its time, reason and size")
    check(L.eval('TEXT_SHOWN("Our Farm")') is True, "...under the Realm's name")
    L.execute('CLICK(BUTTON("BACK UP NOW")); TICK(2)')
    check(L.eval('LAST_ACT("realm_backup_now") and LAST_ACT("realm_backup_now")[2]') == "4R5BJRNGWF", "BACK UP NOW backs up the shown Realm")
    L.execute('CLICK(BUTTON("RESTORE", 2)); TICK(2)')
    a = L.eval('LAST_ACT("realm_restore")')
    check(a is not None and a[2] == "4R5BJRNGWF" and a[3] == "2026-10-31 13.00.00 before opening" and a[4] == "2026-10-31 13:00:00",
          "RESTORE on the second row restores that copy of that Realm")
    L.execute('CLICK(BUTTON("NEXT REALM")); TICK(6)')
    check(L.eval('COUNT("realm_backups", "7K2M9P4Q1Z")') >= 1 and L.eval('TEXT_SHOWN("10-30 09:00   before joining   5 KB")') is True,
          "NEXT REALM shows the other Realm's copies")
    L.execute('CLICK(BUTTON("RESTORE", 1)); TICK(2)')
    check(L.eval('LAST_ACT("realm_restore")[2]') == "7K2M9P4Q1Z", "and RESTORE there is for that Realm")
    L.execute('CLICK(BUTTON("NEW REALM")); TICK(6)')
    check(L.eval('SHOWN(RB)') is False and L.eval('SHOWN(BOX("RealmNew"))') is True, "the first tab brings its page back")
    L.execute('CLICK(RCHEST()); TICK(6); CLICK(RCHEST()); TICK(6)')
    check(L.eval('SHOWN(RB)') is False and L.eval('SHOWN(BOX("RealmNew"))') is True, "a second press of the chest closes the backups")
    L.execute('CLICK(RCHEST()); TICK(6)')
    L.execute('MODEL.current = { id = "4R5BJRNGWF", name = "Our Farm" }; TICK(6)')
    check(L.eval('SHOWN(RCHEST())') is False and L.eval('SHOWN(RB)') is False, "in a Realm: no chest, the backups close")
    check(L.eval('COUNT("realm_open")') == 0 and L.eval('COUNT("realm_remove")') == 0, "nothing else was triggered")
    check(jerrors(L) == [], "no warnings: %s" % jerrors(L))


@test
def realm_backup_tab_restore_guard(L, tmp):
    """Same restriction as the CO-OP tab (ctx.can_restore) plus no Realm session: no RESTORE, no BACK UP NOW then."""
    for why, setup in (("co-op open / session log (can_restore false)", "CAN_RESTORE = false"),
                       ("a Realm session is open (model not free)", "MODEL.free = false")):
        L = journal_runtime()
        L.execute('CLICK(REALMS_TAB); TICK(6); CLICK(RCHEST()); TICK(6)')
        L.execute(setup + '; TICK(6)')
        check(L.eval('SHOWN(BUTTON("RESTORE", 1))') is False and L.eval('SHOWN(BUTTON("BACK UP NOW"))') is False, "%s: the buttons are hidden" % why)
        L.execute('CLICK(BUTTON("RESTORE", 1)); CLICK(BUTTON("BACK UP NOW")); TICK(2)')
        check(L.eval('COUNT("realm_restore")') == 0 and L.eval('COUNT("realm_backup_now")') == 0, "%s: pressing them does nothing" % why)
    L = journal_runtime()
    L.execute('CLICK(REALMS_TAB); TICK(6); CLICK(RCHEST()); TICK(6)')
    check(L.eval('SHOWN(BUTTON("RESTORE", 1))') is True, "(control) with nothing open they show")


@test
def realm_backup_code_stays_apart(L, tmp):
    """backups.lua never writes the Realm's folder (realm.lua owns it); the co-op page and journal code have no savefs."""
    src = open(os.path.join(SCRIPTS, "mirror", "backups.lua"), encoding="utf-8").read()
    check("SurrounSyncRealms" not in src, "backups.lua doesn't name the Realms folder: restore goes through realm.store_character")


def main():
    only = sys.argv[1] if len(sys.argv) > 1 else ""
    for fn in TESTS:
        if not fn.__name__.startswith(only):
            continue
        print(fn.__name__)
        tmp = tempfile.mkdtemp(prefix="mirror_saves_")
        os.environ["LOCALAPPDATA"] = tmp
        try:
            fn(fresh(tmp), tmp)
        except Exception as e:
            check(False, "%s raised %s" % (fn.__name__, e))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    print("\n%s" % ("ALL PASSED" if not fails else "%d FAILED" % len(fails)))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
