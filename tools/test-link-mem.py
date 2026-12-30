"""The game's link through the bridge's memory (link_mem.lua + bridge/MemLink.cs) with the real bridges over local TCP:
that a program holding the link files (an antivirus scan, a busy disk) no longer stops the game, and what happens when
the bridge restarts, hangs, is an older one, or the game stands still.

    pip install --target <dir> lupa, set PYTHONPATH=<dir>, then: python tools/test-link-mem.py [case ...]

Every case runs in its own process, all at the same time (about 40 s). SURROUNSYNC_BRIDGE = another bridge exe.
"""
import ctypes, os, random, shutil, socket, struct, subprocess, sys, tempfile, threading, time
from ctypes import wintypes

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS = os.path.join(ROOT, "mod", "SurrounSync", "Scripts")
EXE = os.environ.get("SURROUNSYNC_BRIDGE") or os.path.join(ROOT, "mod", "SurrounSync", "bridge", "SurrounSyncBridge.exe")
fails = []


def check(cond, what):
    print(("  ok   " if cond else "  FAIL ") + what)
    if not cond:
        fails.append(what)


# ---- a program that holds files the way a scanner does: whoever opens one waits until it lets go ----

def hold(paths, secs, until):
    """A batch oplock on each path: the next open of it (by anyone) waits until this handle is closed, `secs` later."""
    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.CreateFileW.restype = wintypes.HANDLE
    k.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
    k.CreateEventW.restype = wintypes.HANDLE
    k.CloseHandle.argtypes = [wintypes.HANDLE]
    k.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]

    class OVERLAPPED(ctypes.Structure):
        _fields_ = [("Internal", ctypes.c_void_p), ("InternalHigh", ctypes.c_void_p), ("Offset", wintypes.DWORD),
                    ("OffsetHigh", wintypes.DWORD), ("hEvent", wintypes.HANDLE)]
    k.DeviceIoControl.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD,
                                  ctypes.POINTER(wintypes.DWORD), ctypes.POINTER(OVERLAPPED)]
    BATCH_OPLOCK, PENDING, BAD = 0x00090008, 997, wintypes.HANDLE(-1).value
    held = [0]

    def one(path):
        while time.time() < until:
            h = k.CreateFileW(path, 0x80000000, 7, None, 3, 0x40000000, None)
            if h == BAD or h is None:
                time.sleep(0.02)
                continue
            ov = OVERLAPPED()
            ov.hEvent = k.CreateEventW(None, True, False, None)
            n = wintypes.DWORD()
            ok = k.DeviceIoControl(h, BATCH_OPLOCK, None, 0, None, 0, ctypes.byref(n), ctypes.byref(ov))
            if not ok and ctypes.get_last_error() == PENDING:
                while time.time() < until and k.WaitForSingleObject(ov.hEvent, 200) != 0:
                    pass
                if time.time() < until:
                    held[0] += 1
                    time.sleep(secs)
                k.CloseHandle(h)
                time.sleep(1.0)
            else:
                k.CloseHandle(h)
                time.sleep(0.002)
            k.CloseHandle(ov.hEvent)
    th = [threading.Thread(target=one, args=(p,)) for p in paths]
    for t in th:
        t.start()
    for t in th:
        t.join()
    print("held %d" % held[0])


# ---- two games and their bridges ----

def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Pair:
    def __init__(self, auto=False, game_mem=True, bridge_mem=True):
        self.base = tempfile.mkdtemp(prefix="mirror_mem_")
        self.auto, self.game_mem, self.bridge_mem = auto, game_mem, bridge_mem
        self.port = free_port()
        self.A, self.B = (os.path.join(self.base, "SurrounDead", n) for n in ("Link_Host", "Link_Guest"))
        os.makedirs(self.A), os.makedirs(self.B)
        os.environ["LOCALAPPDATA"] = self.base
        self.procs = {}
        self.start("host")
        self.start("guest")
        self.H, self.G = self.game("host", "Link_Host"), self.game("guest", "Link_Guest")
        self.seq = 0
        self.poses = {"H": 0, "G": 0}
        self.got = {}       # "H"/"G" -> blob name -> every text seen, in order

    def start(self, role):
        d = self.A if role == "host" else self.B
        args = [EXE, "--role", "auto" if self.auto else role, "--dir", d, "--test-net", str(self.port), "--no-game-check"]
        if role == "guest" and not self.auto:
            args += ["--peer", "1001"]
        env = dict(os.environ)
        env.pop("SURROUNSYNC_NO_MEM", None)
        if not self.bridge_mem:
            env["SURROUNSYNC_NO_MEM"] = "1"
        self.procs[role] = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)

    def game(self, role, link_dir):
        from lupa import lua54
        L = lua54.LuaRuntime(unpack_returned_tuples=True)
        L.execute(r'''
            local scripts, role, link_dir, memory, auto = ...
            package.path = scripts .. "\\?.lua;" .. scripts .. "\\mirror\\?.lua;" .. package.path
            opens = 0
            local real = io.open
            io.open = function(...) opens = opens + 1; return real(...) end
            lines = {}
            local function out(m) lines[#lines + 1] = tostring(m) end
            package.preload["mirror.log"] = function() return { info = out, warn = out, error = out, debug = function() end } end
            link = require("mirror.link")
            mem = require("mirror.link_mem")
            link.start_bridge = function() end          -- the test starts the bridges itself
            link.configure({ transport = "steam", link_dir = link_dir, link_memory = memory, netsim = { enabled = false }, steam = {} })
            if auto then link.start_lobby() else link.open(role, 1001) end
        ''', SCRIPTS, role, link_dir, self.game_mem, self.auto)
        if self.auto:       # (the menu: HOST / JOIN come once the lobby is there; a starting bridge clears older commands)
            t0 = time.time()
            while time.time() - t0 < 15 and not L.eval("link.lobby() ~= nil"):
                L.execute("link.idle_tick(0.1)")
                time.sleep(0.05)
            L.execute("local role = ...; link.open(role, 1001)", role)
        return L

    def frame(self, h=True, g=True, blobs=(), swarm=True):
        """One frame of each game that isn't standing still; returns how long the host's took (ms)."""
        self.seq += 1
        took = 0.0
        for on, k, L in ((h, "H", self.H), (g, "G", self.G)):
            if not on:
                continue
            t0 = time.perf_counter()
            L.execute('local s, swarm = ...; link.tick(0.016); link.send(s, "1.0 2.0 " .. s); link.lobby(); '
                      'if swarm and s % 6 == 0 then link.put_blob("zombies", string.rep("Z 12 1 2 3 165000.0 180000.0\\n", 60) .. s) end',
                      self.seq, swarm)
            if self.auto and k == "H" and self.seq % 60 == 0:      # (the menu's ACCEPT)
                L.execute('local l = link.lobby(); local q = l and l.requests[1]; if q then link.bridge_cmd("accept " .. q.id) end')
            r = L.eval('link.poll()')
            if r is not None and r != (None, None):
                self.poses[k] += 1
            for name in ("zombies",) + tuple(blobs):
                v = L.eval('link.get_blob("%s")' % name)
                if v is not None:
                    self.got.setdefault(k, {}).setdefault(name, []).append(v)
            if k == "H":
                took = (time.perf_counter() - t0) * 1000
        return took

    def run(self, secs, until=None, **kw):
        t0, worst = time.time(), 0.0
        while time.time() - t0 < secs:
            worst = max(worst, self.frame(**kw))
            if until and until():
                break
            time.sleep(0.012)
        return worst

    def connected(self):
        return self.poses["H"] > 3 and self.poses["G"] > 3 and (not (self.game_mem and self.bridge_mem) or self.on("H") and self.on("G"))

    def on(self, k):
        return bool((self.H if k == "H" else self.G).eval("mem.on()"))

    def lines(self, k):
        L = self.H if k == "H" else self.G
        return [L.eval("lines[%d]" % (i + 1)) for i in range(L.eval("#lines"))]

    def log(self, role):
        d = self.A if role == "host" else self.B
        s = ""
        for n in ("mirror_bridge.log", "mirror_bridge_%s.log" % role):
            p = os.path.join(d, n)
            if os.path.exists(p):
                with open(p, encoding="utf-8", errors="replace") as f:
                    s += f.read()
        return s

    def files(self, d):
        """The link files the game in this folder reads (its own, from before it was connected, stay: nobody reads them)."""
        tail = "_guest.txt" if d == self.A else "_host.txt"
        return sorted(f for f in os.listdir(d) if f.startswith(("mirror_link_", "mirror_index_", "mirror_zombies_")) and f.endswith(tail))

    def close(self):
        if fails:
            for role in ("host", "guest"):
                print("       --- %s's bridge\n%s" % (role, "\n".join("       " + x for x in self.log(role).splitlines()[-30:])))
        for L in (self.H, self.G):
            L.execute("mem.forget()")       # (closes the file: its folder can go)
        for p in self.procs.values():
            p.kill()
            p.wait()
        time.sleep(0.2)
        shutil.rmtree(self.base, ignore_errors=True)


def held_files(memory):
    """The antivirus case. Returns (the host game's longest frame in ms, files the host game opened a second)."""
    p = Pair(game_mem=memory, bridge_mem=memory)
    try:
        p.run(20, p.connected)
        check(p.connected(), "%s: both games are connected" % ("memory" if memory else "files"))
        p.run(1.0)
        paths = [os.path.join(p.A, n) for n in ("mirror_link_host.txt", "mirror_link_guest.txt", "mirror_index_guest.txt",
                                                "mirror_zombies_guest.txt", "mirror_mem.bin")]
        holder = subprocess.Popen([sys.executable, "-I", os.path.abspath(__file__), "--hold", "1.5", "8"] + paths,
                                  stdout=subprocess.PIPE, text=True)
        n0, o0, t0 = p.poses["G"], p.H.eval("opens"), time.time()
        worst = p.run(9.0)
        secs = time.time() - t0
        held = holder.communicate(timeout=20)[0].strip()
        rate = (p.H.eval("opens") - o0) / secs
        return worst, rate, held, (p.poses["G"] - n0) / secs, p.files(p.A)
    finally:
        p.close()


def case_files():
    worst, rate, held, poses, _ = held_files(False)
    print("       files: longest frame %.0f ms, %.0f files opened a second, %s" % (worst, rate, held))
    check(worst > 1000, "the files the old way: a scan of a link file stops the game for its whole length (%.0f ms)" % worst)


def case_memory():
    worst, rate, held, poses, left = held_files(True)
    print("       memory: longest frame %.0f ms, %.1f files opened a second, %s, %.0f poses a second at the guest" % (worst, rate, held, poses))
    # (a file is held for 1.5 s; well below that, with room for a busy shared CI runner)
    check(worst < 500, "through memory: the same scanner never stops the game (longest frame %.0f ms)" % worst)
    check(rate == 0, "through memory: the game opens no file while playing (%.2f a second)" % rate)
    check(poses > 10,"through memory: the guest keeps getting the host's position (%.0f a second)" % poses)
    check(not left, "through memory: no file is left that the game would read after going back to files (%s)" % ", ".join(left))


def case_old_bridge():
    p = Pair(game_mem=True, bridge_mem=False)
    try:
        p.H.execute('link.put_blob("hello", "host hello")')
        p.run(20, lambda: p.connected() and "hello" in p.got.get("G", {}), blobs=("hello",))
        check(p.connected() and p.got.get("G", {}).get("hello") == ["host hello"], "a bridge without it: the new mod plays through files")
        check(not p.on("H"), "a bridge without it: the mod knows it isn't there")
    finally:
        p.close()


def case_old_mod():
    p = Pair(game_mem=False, bridge_mem=True)
    try:
        p.H.execute('link.put_blob("hello", "host hello")')
        p.run(20, lambda: p.connected() and "hello" in p.got.get("G", {}), blobs=("hello",))
        check(p.connected() and p.got.get("G", {}).get("hello") == ["host hello"], "a mod without it: the new bridge plays through files")
        check("reached through memory" not in p.log("host"), "a mod without it: the bridge never counts it as reached")
    finally:
        p.close()


def case_big():
    p = Pair()
    try:
        p.run(20, p.connected)
        rnd = random.Random(5)
        big = "".join(rnd.choice("0123456789abcdef\n") for _ in range(2500000))
        # (more than the whole ring, with the swarm going on, and a newer text in the middle of the first)
        p.H.execute('local t = ...; link.put_blob("file_big", "first " .. t)', big)
        p.run(0.05)
        p.H.execute('local t = ...; link.put_blob("file_big", "second " .. t)', big)
        p.run(25, lambda: any(v.startswith("second") for v in p.got.get("G", {}).get("file_big", [])), blobs=("file_big",))
        got = p.got.get("G", {}).get("file_big", [])
        check(bool(got) and got[-1] == "second " + big, "a text bigger than the ring arrives whole, the newest one (%s)" % [v[:6] for v in got])
        check(all(v[v.index(" ") + 1:] == big for v in got), "no mix of an older and a newer text")
        p.run(1.5)
        n = p.got["G"]["zombies"]
        nums = [int(v.rsplit("\n", 1)[1]) for v in n]
        check(nums == sorted(nums) and len(nums) > 5, "the swarm goes on meanwhile, in order (%d)" % len(nums))
    finally:
        p.close()


def case_restart():
    p = Pair()
    try:
        p.H.execute('link.put_blob("hello", "host hello")')
        p.run(20, lambda: p.connected() and "hello" in p.got.get("G", {}), blobs=("hello",))
        check(p.connected(), "restart: connected before")
        p.procs["host"].kill(), p.procs["host"].wait()
        p.run(1.5)
        p.start("host")
        p.poses = {"H": 0, "G": 0}
        p.G.execute('link.reset_blob("hello")')
        p.got = {}
        p.run(25, lambda: p.poses["G"] > 20 and p.poses["H"] > 20 and p.on("H"), blobs=("hello",))
        check(p.on("H"), "the bridge is started again: the game finds it in memory (%s)" % p.lines("H")[-2:])
        check(p.poses["G"] > 20 and p.poses["H"] > 20, "...and both games hear each other again (%s)" % p.poses)
        p.H.execute('link.put_blob("life", "dead")')
        p.run(8, lambda: "life" in p.got.get("G", {}), blobs=("life", "hello"))
        check(p.got.get("G", {}).get("life") == ["dead"], "...what comes after arrives")
        check("got hello" in p.log("guest") and p.log("host").count("sent hello") == 1, "...the new bridge has the one-time hello, sent once")
    finally:
        p.close()


def case_sessions():
    p = Pair()
    try:
        p.H.execute('mem.put("mirror_voice.txt", "on 0 key 86 volume 20 dist 5.0 walkie 1 talk 0"); link.put_blob("bye", "stop 1")')
        p.run(20, lambda: p.connected() and "bye" in p.got.get("G", {}), blobs=("bye",))
        check(p.got.get("G", {}).get("bye") == ["stop 1"], "sessions: the first one ends with its goodbye")
        p.H.execute('link.open("host", 1001); link.put_blob("hello", "second session")')
        p.run(1.0)
        p.procs["host"].kill(), p.procs["host"].wait()
        p.run(1.5)
        p.G.execute('link.reset_blob("hello")')
        p.start("host")
        p.got = {}
        p.run(25, lambda: p.on("H") and "hello" in p.got.get("G", {}), blobs=("hello",))
        p.run(2.0, blobs=("hello",))
        got = p.got.get("G", {})
        check(got.get("hello") == ["second session"], "...the bridge started anew in the second one has that one's messages (%s)" % got.get("hello"))
        # (asked of the sender: this guest's own bridge still has the goodbye from before)
        check("sent hello" in p.log("host") and "sent bye" not in p.log("host"), "...and doesn't send the first one's goodbye")
        # (a bridge starts its log anew)
        check(p.log("host").count("voice: walkie on") == 1, "...the voice settings, put once, reach the new bridge too")
    finally:
        p.close()


def suspend(pid, on):
    nt, k = ctypes.WinDLL("ntdll"), ctypes.WinDLL("kernel32")
    k.OpenProcess.restype = wintypes.HANDLE
    k.CloseHandle.argtypes = [wintypes.HANDLE]
    h = k.OpenProcess(0x0800, False, pid)
    for f in (nt.NtSuspendProcess, nt.NtResumeProcess):
        f.argtypes = [wintypes.HANDLE]
    (nt.NtSuspendProcess if on else nt.NtResumeProcess)(h)
    k.CloseHandle(h)


def case_hang():
    p = Pair(auto=True)
    try:
        p.run(25, p.connected)
        check(p.connected(), "commands: connected through the menu's bridge (host / join came through)")
        for i in range(1, 11):
            p.H.execute('link.bridge_cmd("kick %d")' % i)
        p.run(1.0)
        suspend(p.procs["host"].pid, True)
        p.run(1.0)
        for i in range(11, 16):
            p.H.execute('link.bridge_cmd("kick %d")' % i)
        worst = p.run(11.5)
        off = not p.on("H")
        for i in range(16, 21):
            p.H.execute('link.bridge_cmd("kick %d")' % i)
        p.run(1.0)
        suspend(p.procs["host"].pid, False)
        p.poses = {"H": 0, "G": 0}
        p.run(20, lambda: p.on("H") and p.poses["G"] > 20 and p.poses["H"] > 20 and "id 20\n" in p.log("host"))
        said = [int(x.split("id ")[1]) for x in p.log("host").splitlines() if "nobody with id" in x]
        check(off, "a bridge that hangs for 13 s: the game notices")
        check(p.on("H") and p.poses["G"] > 20, "...and is back in memory once it goes on (%s)" % p.lines("H")[-3:])
        check(said == list(range(1, 21)), "commands before, during and after it: each once and in order (%s)" % said)
        check(worst < 250, "...the game itself never waits for it (%.0f ms)" % worst)
    finally:
        p.close()


def case_freeze():
    p = Pair()
    try:
        p.run(20, p.connected)
        p.G.execute('link.put_blob("sky", "one")')
        p.run(5, lambda: "sky" in p.got.get("H", {}), blobs=("sky",))
        p.got = {}
        # an older run's voice settings on disk (they were written there then), today's through memory
        old = os.path.join(p.A, "mirror_voice.txt")
        with open(old, "w") as f:
            f.write("on 1 key 86 volume 100 dist 5.0 walkie 1 talk 0")
        os.utime(old, (time.time() - 3600,) * 2)
        p.H.execute('mem.put("mirror_voice.txt", "on 0 key 86 volume 20 dist 5.0 walkie 0 talk 0")')
        p.run(1.0)
        before = p.log("host").count("voice: walkie on")
        t0 = time.time()
        n = 0
        while time.time() - t0 < 17.5:       # (the host's game loads a world: no frame for 17 s; the guest's plays on)
            n += 1
            if n % 40 == 0:
                p.G.execute('link.put_blob("sky", "n%d")' % n)
            p.frame(h=False)
            time.sleep(0.012)
        wrote = p.files(p.A)
        check(bool(wrote) and "writing files too" in p.log("host"), "a game that stands still for 17 s: its bridge writes files again (%s)" % wrote)
        check(p.log("host").count("voice: walkie on") == before, "...an older run's voice settings on disk don't come back meanwhile")
        p.H.execute('mem.put("mirror_voice.txt", "on 0 key 86 volume 20 dist 5.0 walkie 1 talk 0")')
        p.run(1.5)
        check(p.log("host").count("voice: walkie on") == before + 1, "...a change made afterwards arrives")
        p.G.execute('link.put_blob("sky", "last")')
        p.run(6, lambda: p.got.get("H", {}).get("sky", [""])[-1] == "last" and not p.files(p.A), blobs=("sky",))
        sky = p.got.get("H", {}).get("sky", [])
        order = [int(x[1:]) for x in sky if x[0] == "n"]
        check(sky and sky[-1] == "last" and order == sorted(order), "...it gets the newest state after, never an older one again (%s)" % sky[-4:])
        nums = [int(v.rsplit("\n", 1)[1]) for v in p.got["H"].get("zombies", [])]
        check(nums == sorted(nums) and len(nums) > 3, "...and the swarm in order")
        check(p.on("H") and not p.files(p.A), "...through memory as before, the files are gone (%s)" % p.files(p.A))
    finally:
        p.close()


def case_garbage():
    p = Pair()
    try:
        p.run(20, p.connected)
        with open(os.path.join(p.A, "mirror_mem.bin"), "r+b") as f:
            f.seek(128)
            f.write(b"\xff" * 56)                       # the game's header
            f.flush()
            p.run(1.0)
            f.seek(4096)
            f.write(os.urandom(1048576))                # the bridge's ring, while it writes there
            f.seek(4096 + 1048576)
            f.write(os.urandom(1048576))                # the game's
            f.flush()
        p.run(0.5)
        with open(os.path.join(p.A, "mirror_mem.bin"), "r+b") as f:
            f.seek(0)
            f.write(struct.pack("<q", 7) + os.urandom(48))   # the bridge's header
        p.poses = {"H": 0, "G": 0}
        p.run(25, lambda: p.on("H") and p.poses["G"] > 40 and p.poses["H"] > 40)
        check(p.on("H") and p.poses["G"] > 40 and p.poses["H"] > 40, "a file written over with rubbish: both sides find each other again (%s, %s)" % (p.poses, p.lines("H")[-2:]))
        check(p.procs["host"].poll() is None, "...and the bridge is still running")
    finally:
        p.close()


CASES = {n[5:]: f for n, f in list(globals().items()) if n.startswith("case_")}


def main():
    if sys.argv[1:2] == ["--hold"]:
        hold(sys.argv[4:], float(sys.argv[2]), time.time() + float(sys.argv[3]))
        return 0
    if sys.argv[1:2] == ["--case"]:
        CASES[sys.argv[2]]()
        return 1 if fails else 0
    try:
        import lupa.lua54  # noqa: F401
    except ImportError:
        print("needs lupa (Lua 5.4 for Python): pip install --target <dir> lupa, then set PYTHONPATH=<dir>")
        return 2
    if not os.path.exists(EXE):
        print("build the bridge first: tools\\build-bridge.ps1")
        return 2
    names = sys.argv[1:] or list(CASES)
    ps = [(n, subprocess.Popen([sys.executable, os.path.abspath(__file__), "--case", n], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, encoding="utf-8", errors="replace", stdin=subprocess.DEVNULL)) for n in names]
    bad = 0
    for n, p in ps:
        try:
            out = p.communicate(timeout=120)[0]
        except subprocess.TimeoutExpired:
            p.kill()
            out = p.communicate()[0] + "  FAIL timed out\n"
        print("%s:\n%s" % (n, out.rstrip()))
        bad += out.count("  FAIL ") or (1 if p.returncode else 0)
    print("\n%s" % ("ALL PASSED" if not bad else "%d FAILED" % bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
