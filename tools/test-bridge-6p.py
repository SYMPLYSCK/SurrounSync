"""A full game (6 players) through SurrounSyncBridge.exe, without Steam or the game: one host bridge and five guest
bridges over TCP on 127.0.0.1. Every player reaches every other one, a seventh is turned away, a crashed guest gets its
place back, and the traffic of six players stays inside the bridges' packet limits (over them they kick each other).

    python tools/test-bridge-6p.py      (build the bridge first: tools/build-bridge.ps1)
"""
import os, re, shutil, sys, tempfile, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from importlib import import_module
tb = import_module("test-bridge")
fp = import_module("test-bridge-4p")
roster, pose, read_pose, check, fails = fp.roster, fp.pose, fp.read_pose, fp.check, fp.fails

IDS = (1002, 1003, 1004, 1005, 1006)
ALL = {"1001"} | {str(i) for i in IDS}
POSE = ("-120345.1 98765.4 1234.5 271.3 -350.1 220.4 0.0 5 " + "0.123 " * 60)[:370]   # (a real pose packet: about 390 bytes)


def read(p):
    try:
        with open(p, encoding="utf-8") as f:
            return f.read()
    except OSError:      # missing yet, or denied while the bridge replaces it
        return ""


class Game:
    """the six bridges; slot 0 = the host, slot n = the n-th guest"""

    def __init__(self, env=None):
        self.port, self.env = fp.free_port(), env or {}
        self.base = tempfile.mkdtemp(prefix="mirror_bridge_6p_")
        self.dir = {s: os.path.join(self.base, "p%d" % s) for s in range(7)}
        for d in self.dir.values():
            os.makedirs(d)
        self.procs = {}

    def start(self, slot, env=None):
        role = "guest" if slot else "host"
        self.procs[slot] = fp.start(role, self.dir[slot], 1001 + slot if slot else None,
                                    env=dict(os.environ, **dict(self.env, **(env or {}))), port=self.port)

    def kill(self, slot):
        p = self.procs.pop(slot)
        p.kill()
        p.wait()

    def peers(self, slot):
        return (roster(self.dir[slot]) or {}).get("peers", {})

    def sees(self, slot, ids):
        p = self.peers(slot)
        return set(p) == ids and all(x["state"] == "connected" for x in p.values())

    def everyone(self, slots=range(6)):
        ids = {str(1001 + s) for s in slots}
        return all(self.sees(s, ids - {str(1001 + s)}) for s in slots)

    def fill(self, host_env=None):
        self.start(0, host_env)
        time.sleep(0.5)
        for n in range(1, 6):     # in order: slots follow the connect order
            self.start(n)
            tb.wait_for(lambda: len(self.peers(0)) == n and all(x["state"] == "connected" for x in self.peers(0).values()), 20)
        return tb.wait_for(self.everyone, 40)

    # the file tags one player uses for another: the two-player names on the host <-> guest 1 / guest <-> host links
    def out(self, me, to):
        return ("host" if to == 1 else "to%d" % to) if me == 0 else "guest" if to == 0 else "to%d" % to

    def inn(self, me, frm):
        return ("guest" if frm == 1 else "from%d" % frm) if me == 0 else "host" if frm == 0 else "from%d" % frm

    def log(self, slot):
        return tb.log_of(self.dir[slot], "mirror_bridge_%s.log" % ("guest" if slot else "host"))

    def rx(self, slot):
        # packets this player's link to the host brought it, everybody's among them
        m = re.search(r"pkts tx (\d+) rx (\d+)", read(os.path.join(self.dir[slot], "mirror_bridge_status_guest.txt")))
        return int(m.group(2)) if m else 0

    def host_kb(self):
        n = 0
        for s in range(1, 6):
            m = re.search(r"KB tx (\d+)", read(os.path.join(self.dir[0], "mirror_bridge_status_%s.txt" % self.out(0, s))))
            n += int(m.group(1)) if m else 0
        return n

    def close(self):
        for s in list(self.procs):
            try:
                self.kill(s)
            except OSError:
                pass
        if fails:
            for s in range(7):
                if self.log(s):
                    print("--- slot %d\n%s" % (s, self.log(s).strip()[-1800:]))
        shutil.rmtree(self.base, ignore_errors=True)


def pairs_ok(g, text):
    """one blob from every player to every other one -> the pairs that did not get theirs"""
    pairs = [(a, b) for a in range(6) for b in range(6) if a != b]
    for a, b in pairs:
        tb.put_blob(g.dir[a], "look", g.out(a, b), "%s %d to %d" % (text, a, b))
    left = set(pairs)

    def done():
        for a, b in list(left):
            if tb.get_blob(g.dir[b], "look", g.inn(b, a)) == "%s %d to %d" % (text, a, b):
                left.discard((a, b))
        return not left
    tb.wait_for(done, 30)
    return sorted(left)


def full_game():
    print("six players")
    g = Game()
    try:
        check(g.fill(), "host and five guests: everyone is connected to everyone")
        r = g.peers(0)
        check([r.get(str(i), {}).get("slot") for i in IDS] == [1, 2, 3, 4, 5]
              and [r.get(str(i), {}).get("out") for i in IDS] == ["host", "to2", "to3", "to4", "to5"],
              "slots 1 to 5 in the order they came, each with its own files")
        check(roster(g.dir[5])["slot"] == 5 and g.peers(5)["1005"]["out"] == "to4" and g.peers(5)["1005"]["in"] == "from4",
              "the fifth guest knows its slot and the fourth one's files")
        left = pairs_ok(g, "first")
        check(not left, "a blob from every player to every other one arrives, the right one (missing: %s)" % left)
        for a in range(6):
            for b in range(6):
                if a != b:
                    pose(g.dir[a], g.out(a, b), 7, "%d.0 %d.0 3.0" % (a, b))
        check(tb.wait_for(lambda: all("%d.0 %d.0 3.0" % (a, b) in read_pose(g.dir[b], g.inn(b, a))
                                      for a in range(6) for b in range(6) if a != b), 20), "...and so does every pose")
        lobby = lambda s: read(os.path.join(g.dir[s], "mirror_lobby.txt"))
        check("slots 5" in lobby(0) and len(re.findall(r"^player ", lobby(0), re.M)) == 5, "the host's lobby lists five of five guests")

        g.start(6)
        check(tb.wait_for(lambda: "joinerror full" in lobby(6), 15), "a seventh player is told the game is full")
        g.kill(6)

        g.kill(4)
        check(tb.wait_for(lambda: all(g.peers(s).get("1005", {}).get("state") != "connected" for s in (0, 1, 2, 3, 5)), 60),
              "guest 4 crashes: nobody's list shows it connected any more")
        tb.put_blob(g.dir[5], "life", "to3", "still here")
        check(tb.wait_for(lambda: tb.get_blob(g.dir[3], "life", "from5"), 10) == "still here", "the others still reach each other")
        g.start(4)
        check(tb.wait_for(g.everyone, 40), "guest 4 comes back and everyone sees it")
        check(g.peers(0).get("1005", {}).get("slot") == 4 and len(g.peers(0)) == 5, "...in its old slot, once")
        left = pairs_ok(g, "again")
        check(not left, "every pair works again (missing: %s)" % left)
    finally:
        g.close()


def max_players():
    print("MAX PLAYERS (a host started from the menu, as the game does it)")
    g = Game()
    lobby = lambda s: read(os.path.join(g.dir[s], "mirror_lobby.txt"))
    cmd = lambda c: tb.lua_write(os.path.join(g.dir[0], "mirror_bridge_cmd.txt"), c)

    def joins(slot):
        # asks, the host accepts -> "in", "full" or None
        g.start(slot)
        if tb.wait_for(lambda: "request %d" % (1001 + slot) in lobby(0) or "joinerror full" in lobby(slot), 20) and "joinerror full" not in lobby(slot):
            cmd("accept %d" % (1001 + slot))
        return tb.wait_for(lambda: "full" if "joinerror full" in lobby(slot)
                           else g.sees(0, {str(1001 + s) for s in g.procs if s}) and "in", 20) or None
    try:
        g.procs[0] = fp.start("auto", g.dir[0], port=g.port)
        tb.wait_for(lambda: "role idle" in lobby(0), 15)
        cmd("host")
        check(tb.wait_for(lambda: "role host" in lobby(0) and "slots 5" in lobby(0), 15), "without a rule the bridge takes five guests")
        cmd("slots 3")
        check(tb.wait_for(lambda: "slots 3" in lobby(0), 10), "MAX PLAYERS 4 reaches the bridge: three guests")
        check([joins(s) for s in (1, 2, 3)] == ["in"] * 3, "three guests get in")
        check(joins(4) == "full", "a fifth player is told the game is full")
        g.kill(4)
        cmd("slots 9")
        check(tb.wait_for(lambda: "slots 5" in lobby(0), 10), "more than there is room for: five guests")
        check(joins(5) == "in", "raised while playing: the next one gets in")
    finally:
        g.close()


def senders(g, jobs, secs):
    """jobs: per thread a list of (seconds between writes, write(n)); every thread keeps its jobs' pace for secs"""
    end, wrote = time.time() + secs, [0] * len(jobs)

    def run(k, js):
        due = [time.time()] * len(js)
        n = [0] * len(js)
        while time.time() < end:
            t = time.time()
            for i, (every, write) in enumerate(js):
                if t >= due[i]:
                    due[i] = max(due[i] + every, t - every)
                    n[i] += 1
                    write(n[i])
                    wrote[k] += 1
            time.sleep(0.001)
    ts = [threading.Thread(target=run, args=(k, js)) for k, js in enumerate(jobs)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return sum(wrote)


def no_drops(g):
    return [s for s in range(6) if re.search(r"dropped a packet|disconnected |blocked until", g.log(s))]


def traffic():
    print("the traffic of six players")
    g = Game()
    try:
        check(g.fill(), "(setup) six players connected")
        # what a real game sends: everybody's pose to everybody, 30 a second
        time.sleep(2.5)
        t0, rx0, kb0 = time.time(), {s: g.rx(s) for s in range(1, 6)}, g.host_kb()
        jobs = [[(1 / 30.0, lambda n, a=a, b=b: pose(g.dir[a], g.out(a, b), n + 100, POSE)) for b in range(6) if b != a] for a in range(6)]
        wrote = senders(g, jobs, 10)
        time.sleep(2.5)           # (the status files are written every 2 s)
        dt = time.time() - t0
        got = {s: g.rx(s) - rx0[s] for s in range(1, 6)}
        check(wrote >= 0.8 * 30 * 30 * 10, "(setup) the poses were written at their pace (%d of %d)" % (wrote, 30 * 30 * 10))
        check(all(n >= 0.8 * wrote / 6 for n in got.values()),
              "each guest gets the other five's poses (%s of %d packets)" % (sorted(got.values()), wrote / 6))
        print("       the host sends %.0f KB/s for that (%.1f Mbit/s)" % ((g.host_kb() - kb0) / dt, (g.host_kb() - kb0) / dt * 8 / 1000))

        # a crowded moment for one guest: more than one player's limit (600 packets/s) over its one connection
        def small(a, name):
            return lambda n: tb.put_blob(g.dir[a], name, g.out(a, 1), "%d %s" % (n, name))
        jobs = [[(1 / 60.0, lambda n, a=a: pose(g.dir[a], g.out(a, 1), n + 5000, POSE))]
                + [(1 / 35.0, small(a, "busy%d" % k)) for k in range(6)] for a in (0, 2, 3, 4, 5)]
        t0, rx0 = time.time(), g.rx(1)
        senders(g, jobs, 12)
        time.sleep(2.5)
        rate = (g.rx(1) - rx0) / 12.0
        check(rate > 700, "(setup) that is more than one player may send: %.0f packets/s" % rate)
        bad = no_drops(g)
        check(not bad, "nobody drops packets over it (slots that did: %s)" % bad)
        check(g.everyone(), "...and nobody is thrown out")
    finally:
        g.close()


def dead_lanes():
    # (with the longest names there are: the player list is then at its biggest)
    print("six players with long names, the host's reliable lanes dead")
    g = Game({"SURROUNSYNC_TEST_STALL_MS": "4000", "SURROUNSYNC_TEST_LONG_NAMES": "1"})
    try:
        g.fill({"SURROUNSYNC_TEST_DEAD_RELIABLE": "2"})
        check(tb.wait_for(lambda: g.log(0).count("still stopped arriving after") >= 5, 90), "(setup) the host switched all five guests over")
        check(tb.wait_for(g.everyone, 40), "everyone still sees everyone")
        left = pairs_ok(g, "dead")
        check(not left, "a blob from every player to every other one arrives (missing: %s)" % left)
        bad = no_drops(g)
        check(not bad, "nobody drops packets (slots that did: %s)" % bad)
    finally:
        g.close()


def main():
    if not os.path.exists(tb.EXE):
        print("build the bridge first: tools\\build-bridge.ps1")
        return 2
    for t in (full_game, max_players, traffic, dead_lanes):
        if len(sys.argv) < 2 or any(a in t.__name__ for a in sys.argv[1:]):
            t()
    print("\n%s" % ("ALL PASSED" if not fails else "%d FAILED" % len(fails)))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
