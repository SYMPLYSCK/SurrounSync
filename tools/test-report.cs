// Tests the bug report diagnosis (bridge/Diagnose.cs + Report in bridge/Common.cs) on made-up game folders whose
// log lines are copied from real tester reports. Built and run by tools/test-report.py.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text;
using SurrounSyncShared;

static class TestReport
{
    static int failed;
    static string root;
    static string noHangs;   // the run's own empty hangs folder: real freeze notes on this PC must not leak into the tests

    static void Check(bool ok, string what)
    {
        Console.WriteLine((ok ? "  ok   " : "  FAIL ") + what);
        if (!ok) failed++;
    }

    static string Dir(string name)
    {
        string d = Path.Combine(root, name);
        if (Directory.Exists(d)) Directory.Delete(d, true);
        Directory.CreateDirectory(Path.Combine(d, "win64", "ue4ss", "Mods", "SurrounSync", "Scripts", "mirror"));
        Directory.CreateDirectory(Path.Combine(d, "local", "Saved", "Crashes"));
        File.WriteAllText(Path.Combine(d, "win64", "ue4ss", "Mods", "SurrounSync", "Scripts", "mirror", "version.lua"),
            "local version = {}\nversion.VERSION = \"0.11.0\"\nversion.PROTOCOL = 47\nreturn version\n");
        File.WriteAllText(Path.Combine(d, "win64", "ue4ss", "UE4SS.log"), "[2026-10-24] Event loop start\n");
        File.WriteAllBytes(Path.Combine(d, "win64", "ue4ss", "UE4SS.dll"), new byte[] { 77, 90 });
        File.WriteAllText(Path.Combine(d, "win64", "ue4ss", "Mods", "mods.txt"), "SurrounSync : 1\nKeybinds : 1\nSDTrainer : 1\n");
        return d;
    }

    static void Log(string d, string file, IEnumerable<string> lines, DateTime when)
    {
        string p = Path.Combine(d, "win64", file);
        File.WriteAllLines(p, lines);
        File.SetLastWriteTime(p, when);
    }

    static void Crash(string d, string name, string msg, string stack, DateTime when)
    {
        string c = Path.Combine(d, "local", "Saved", "Crashes", name);
        Directory.CreateDirectory(c);
        File.WriteAllText(Path.Combine(c, "CrashContext.runtime-xml"),
            "<FGenericCrashContext><RuntimeProperties><ErrorMessage>" + msg + "</ErrorMessage><CallStack>" + stack +
            "</CallStack></RuntimeProperties></FGenericCrashContext>");
        File.WriteAllBytes(Path.Combine(c, "UEMinidump.dmp"), new byte[16]);
        File.SetLastWriteTime(Path.Combine(c, "CrashContext.runtime-xml"), when);
        Directory.SetLastWriteTime(c, when);
    }

    static Diagnosis Run(string d) { return Diagnose.Run(Path.Combine(d, "win64"), Path.Combine(d, "local")); }

    static Finding Find(Diagnosis g, string titlePart)
    {
        return g.Findings.FirstOrDefault(f => f.Title.Contains(titlePart));
    }

    static string L(string time, string level, string text) { return time + " [SurrounSync][" + level + "] " + text; }

    const string Status = "phase1[guest]: rx 24.6/s, last 0.00s ago | ghost guest 1 m from you | zombies: 17 copies";
    const string Tactical = "safe() caught in tactical.send (x50 in 5 s): ...Win64/ue4ss/Mods/SurrounSync/Scripts/mirror\\tactical.lua:51: attempt to compare TrivialObject with number";

    static void RepeatedErrorsAreGroupedAndExplained()
    {
        Console.WriteLine("repeated_errors_are_grouped_and_explained");
        string d = Dir("tactical");
        var lines = new List<string> { L("10:00:00", "INFO", "SurrounSync 0.11.0 (protocol 47) starting (role=auto from mirror_role.txt)"), L("10:00:05", "INFO", Status) };
        for (int i = 0; i < 70; i++) lines.Add(L("10:01:" + (i % 60).ToString("00"), "WARN", Tactical));
        lines.Add(L("10:02:00", "WARN", "safe() caught in tactical.send: ...Win64/ue4ss/Mods/SurrounSync/Scripts/mirror\\tactical.lua:52: attempt to compare TrivialObject with number"));
        Log(d, "mirror_log.txt", lines, DateTime.Now);
        var g = Run(d);
        var f = Find(g, "Flashlight/laser");
        Check(f != null && f.Count == 70 * 50 + 1, "70 batched lines (x50 each) + 1 plain line count as 3501 of one problem");
        Check(g.Groups.Count == 1, "lines that differ only in numbers are one group");
        Check(f != null && f.Severity == "ERROR" && f.Confidence == "confirmed", "a known error is explained, marked confirmed");
        Check(f != null && f.PlayerTry.Contains("Update SurrounSync") && f.Workaround.Contains("Unequip"), "the player gets the fix version and a workaround");
        Check(f != null && f.DevLook.Contains("tactical.lua"), "the developer is pointed at tactical.lua");
        Check(g.Role == "guest", "the role comes from the sync status lines");
    }

    static void VersionMismatchSaveSafetyAndConnection()
    {
        Console.WriteLine("version_mismatch_save_safety_and_connection");
        string d = Dir("mixed");
        var lines = new List<string> { L("11:00:00", "INFO", "phase1[host]: rx 20/s") };
        for (int i = 0; i < 3; i++) lines.Add(L("11:00:1" + i, "ERROR", "phase1: the other game sends poses but no protocol announcement - it runs an OLDER SurrounSync; restart it"));
        lines.Add(L("11:01:00", "ERROR", "slotguard: refused copy_character_home: AutoSave3 is not one of your saves"));
        for (int i = 0; i < 6; i++) lines.Add(L("11:02:0" + i, "WARN", "notify: Lost connection to Dilucaa."));
        lines.Add(L("11:03:00", "ERROR", "safe() caught in vehicles.tick: ...Scripts/mirror\\vehicles.lua:123: attempt to index a nil value (field 'FuelComponent')"));
        Log(d, "mirror_log.txt", lines, DateTime.Now);
        var g = Run(d);
        Check(g.Top != null && g.Top.Title.StartsWith("Save protection") && g.Top.Severity == "CRITICAL", "save safety is the top (CRITICAL) finding");
        var v = Find(g, "different SurrounSync versions");
        Check(v != null && v.Count == 3 && v.Expected != "" && v.Actual != "", "version mismatch: grouped, with expected vs actual");
        var c = Find(g, "Connection to the other player dropped");
        Check(c != null && c.Count == 6 && c.Severity == "ERROR" && c.Confidence == "likely", "6 dropped connections = ERROR, cause only 'likely'");
        Check(g.Peer == "Dilucaa" && g.Role == "host", "the other player's name and this role are known");
        var e = Find(g, "car sync (vehicles.lua:123)");
        Check(e != null && e.What.Contains("wasn't there") && e.DevLook.Contains("vehicles.lua line 123"), "an unknown Lua error names the feature, the plain meaning and the line");
        Check(g.Missing.Any(m => m.Contains("other player") && m.Contains("Dilucaa")), "asks for the other player's report");
    }

    // upgrade 2026-12-23: the other players' logs fetched over the link go into the report, under safe names
    static void PartnerLogsAreInTheReport()
    {
        Console.WriteLine("partner_logs_are_in_the_report");
        string d = Dir("partner");
        Log(d, "mirror_log.txt", new[] { L("11:00:00", "INFO", "phase1[host]: rx 20/s"), L("11:00:01", "WARN", "notify: Lost connection to Dilucaa.") }, DateTime.Now);
        var partners = new List<KeyValuePair<string, string>> {
            new KeyValuePair<string, string>("Dilucaa", "12:00:00 [INFO] Dilucaa's line, mail x@example.com\n"),
            new KeyValuePair<string, string>("Bob", null),
            new KeyValuePair<string, string>("..\\..\\evil:/", "evil's line\n"),
            new KeyValuePair<string, string>("Dilucaa", "the second Dilucaa\n") };
        var g = Diagnose.Run(Path.Combine(d, "win64"), Path.Combine(d, "local"), partners);
        Check(g.Missing.Any(m => m.Contains("recent SurrounSync log of Dilucaa") && m.Contains("partner folder")), "says whose log is in the report");
        Check(g.Missing.Any(m => m.Contains("Asked Bob") && m.Contains("no answer")), "...and who was asked but didn't answer");
        Check(!g.Missing.Any(m => m.StartsWith("Only this player's")), "...not that only this player's files are in it");
        Check(Run(d).Missing.Any(m => m.StartsWith("Only this player's") && m.Contains("Dilucaa")), "nobody asked: the old line");
        Check(Report.SafeName("..\\..\\evil:/") == "______evil__" && Report.SafeName("../..") == "player" && Report.SafeName("a/b") == "a_b"
              && Report.SafeName("Jo Ann-2") == "Jo Ann-2" && Report.SafeName(null) == "player",
              "names go into the zip without a path: " + Report.SafeName("..\\..\\evil:/") + ", " + Report.SafeName("../.."));
        File.WriteAllText(Path.Combine(d, "win64", Game.Exe), "");
        string outDir = Path.Combine(d, "out");
        Directory.CreateDirectory(outDir);
        Report.OutDir = outDir;
        string err;
        string zip = Report.Create(Path.Combine(d, "win64"), out err, false, null, partners);
        Check(zip != null, "the zip is made (" + (err ?? "ok") + ")");
        if (zip == null) return;
        using (var a = ZipFile.OpenRead(zip))
        {
            var names = a.Entries.Select(e => e.FullName).Where(n => n.StartsWith("partner/")).OrderBy(n => n).ToList();
            Check(names.SequenceEqual(new[] { "partner/______evil__/mirror_log.txt", "partner/Dilucaa 2/mirror_log.txt", "partner/Dilucaa/mirror_log.txt" }),
                  "one file per answer, two of one name kept apart, none for the one that didn't answer (" + string.Join(", ", names) + ")");
            string text = new StreamReader(a.GetEntry("partner/Dilucaa/mirror_log.txt").Open()).ReadToEnd();
            Check(text.Contains("Dilucaa's line") && !text.Contains("x@example.com"), "the log is there, scrubbed again");
            string rep = new StreamReader(a.GetEntry("report.txt").Open()).ReadToEnd();
            Check(rep.Contains("recent SurrounSync log of Dilucaa"), "report.txt says so too");
        }
        Report.OutDir = null;
    }

    static void BridgeThatNeverCameUpIsNamed()
    {
        Console.WriteLine("bridge_that_never_came_up_is_named");
        foreach (var why in new[] { "nosteam", "nolog" })
        {
            string d = Dir("bridge-" + why);
            Log(d, "mirror_log.txt", new List<string> {
                L("11:00:00", "INFO", "link: started SurrounSyncBridge (auto) - Steam P2P; its log: mirror_bridge.log"),
                L("11:00:16", "WARN", "menu: SurrounSyncBridge isn't running (no lobby/status file for 15 s), its log says: " + why) }, DateTime.Now);
            var g = Run(d);
            var f = Find(g, why == "nosteam" ? "couldn't reach Steam" : "never started");
            Check(f != null && f.Severity == "ERROR" && f.Confidence == "confirmed" && f.Affects.Contains("joining"),
                  why + ": the connector failure is an ERROR finding that names joining");
        }
        string u = Dir("bridge-unknown");
        Log(u, "mirror_log.txt", new List<string> {
            L("11:00:16", "WARN", "menu: SurrounSyncBridge isn't running (no lobby/status file for 15 s), its log says: nothing known") }, DateTime.Now);
        var gu = Run(u);
        Check(Find(gu, "couldn't reach Steam") == null && Find(gu, "never started") == null, "no cause from the log: neither is claimed");
    }

    static void LeftoverCoopSaveIsNotCritical()
    {
        Console.WriteLine("leftover_coop_save_is_not_critical");
        string d = Dir("leftover");
        var lines = new List<string>();
        for (int i = 0; i < 3; i++) lines.Add(L("20:0" + i + ":44", "ERROR", "slotguard: refused purge: SurrounSync_Session_3 holds a save SurrounSync didn't make - left alone"));
        Log(d, "mirror_log.txt", lines, DateTime.Now);
        var g = Run(d);
        var f = Find(g, "leftover co-op save is kept on purpose");
        Check(f != null && f.Severity == "MINOR" && f.Count == 3, "a kept foreign co-op slot is one MINOR finding, grouped");
        Check(f != null && !f.PlayerTry.Contains("restart") && f.PlayerTry.Contains("SaveGames"), "advice doesn't promise a restart fixes it, names the folder");
        Check(Find(g, "Save protection refused") == null, "not reported as the CRITICAL save-protection finding");
        string d2 = Dir("leftover_mixed");
        Log(d2, "mirror_log.txt", new List<string> {
            L("20:00:44", "ERROR", "slotguard: refused purge: SurrounSync_Session_3 holds a save SurrounSync didn't make - left alone"),
            L("20:05:00", "ERROR", "slotguard: refused copy_character_home: AutoSave3 is not one of your saves") }, DateTime.Now);
        var g2 = Run(d2);
        Check(g2.Top != null && g2.Top.Title.StartsWith("Save protection") && g2.Top.Severity == "CRITICAL", "other refusals stay CRITICAL and on top");
    }

    static void CrashesAreExplainedWithTheModStep()
    {
        Console.WriteLine("crashes_are_explained_with_the_mod_step");
        DateTime at = DateTime.Now.AddMinutes(-20);
        string d = Dir("gpu");
        Log(d, "mirror_log.txt", new[] { L("12:00:00", "INFO", "phase1[host]: rx 20/s") }, at.AddSeconds(-2));
        File.WriteAllText(Path.Combine(d, "win64", "mirror_step.txt"), "12:00:01 game (mod tick done)");
        File.SetLastWriteTime(Path.Combine(d, "win64", "mirror_step.txt"), at.AddSeconds(-1));
        Crash(d, "UECC-1", "GPU Crash dump Triggered", "SurrounDead_Win64_Shipping 0x00007ff6 + 1234", at);
        var g = Run(d);
        Check(g.Top != null && g.Top.Title == "Game crash in the graphics driver" && g.Top.Confidence == "likely", "GPU crash: graphics driver, likely");
        Check(g.Top != null && g.Top.Cause.Contains("wasn't running any of its own code"), "the mod step shows the mod was idle");
        Check(g.Top != null && g.Top.Evidence.Any(x => x.Contains("GPU Crash dump")), "the crash message is evidence");

        // 1.0.1+: the step is only in the ring (crumb.lua); mirror_step.txt holds a note pointing at it
        d = Dir("ue4ss");
        Log(d, "mirror_log.txt", new[] { L("12:00:00", "INFO", "phase1[guest]: rx 20/s") }, at.AddSeconds(-2));
        Func<string, string> slot = s => (s.Length > 99 ? s.Substring(0, 99) : s.PadRight(99)) + "\n";
        File.WriteAllText(Path.Combine(d, "win64", "mirror_steps.txt"),
            slot("130 03:55:43 812.400 hook /Game/JigSInventory/Jigsaw/Widgets/JContextMenu/JigContextMenuComp.JigContextMenuComp_C:OnJigItemRightClick") +
            slot("67 03:55:41 810.100 zombies") + slot("129 03:55:43 812.390 game (mod tick done)"));
        File.SetLastWriteTime(Path.Combine(d, "win64", "mirror_steps.txt"), at.AddSeconds(-1));
        File.WriteAllText(Path.Combine(d, "win64", "mirror_step.txt"), "(SurrounSync 1.0.1+: the current mod step is the newest line of mirror_steps.txt)\n");
        File.SetLastWriteTime(Path.Combine(d, "win64", "mirror_step.txt"), at.AddMinutes(-9));
        Crash(d, "UECC-2", "Unhandled Exception: EXCEPTION_ACCESS_VIOLATION reading address 0x0000000000000040", "UE4SS 0x00007ffa + 1aa", at);
        g = Run(d);
        Check(g.Top != null && g.Top.Title.Contains("UE4SS") && g.Top.Confidence == "likely", "UE4SS crash during a mod hook: likely the mod");
        Check(g.Top != null && g.Top.Cause.Contains("backpack names") && g.Top.DevLook.Contains("names.lua"), "the hook maps to backpack names / names.lua");
        Check(g.Top != null && g.Top.Evidence.Any(x => x.Contains("(mirror_steps.txt): 03:55:43 hook /Game/JigSInventory")),
            "the step is the ring's newest line (highest number, not the last one in the file)");

        d = Dir("known");
        Log(d, "mirror_log.txt", new[] { L("12:00:00", "INFO", "phase1[guest]: rx 20/s") }, at);
        Crash(d, "UECC-3", "Unhandled Exception: EXCEPTION_ACCESS_VIOLATION reading address 0x0000000000000360",
            "SurrounDead_Win64_Shipping 0x00007ff7 + 3ecd5ff", at);
        g = Run(d);
        Check(g.Top != null && g.Top.Title.Contains("car driving over zombie copies"), "a known crash address is recognised");
        Check(g.Missing.Any(m => m.Contains("No SurrounSync step file")), "a missing step file is reported as missing information");

        d = Dir("files");
        Log(d, "mirror_log.txt", new[] { L("12:00:00", "INFO", "x") }, at);
        Crash(d, "UECC-4", "LowLevelFatalError [File:D:\\build\\Archive.cpp] [Line: 762] BulkData compressed header read error. This package may be corrupt!",
            "SurrounDead_Win64_Shipping", at);
        g = Run(d);
        Check(g.Top != null && g.Top.Category == "Crash (game files)" && g.Top.PlayerTry.Contains("Verify integrity"), "a corrupt-package crash says verify the game files");

        d = Dir("hang");
        Log(d, "mirror_log.txt", new[] { L("12:00:00", "INFO", "x") }, at);
        Crash(d, "UECC-5", "GameThread timed out waiting for RenderThread after 120.00 seconds:", "SurrounDead-Win64-Shipping 0x00007ff7 + 13950be", at);
        g = Run(d);
        Check(g.Top != null && g.Top.Category == "Freeze", "a render-thread timeout is a freeze (hang), also with zero mod errors");
    }

    static void TheCrashedRunIsTheOneExplained()
    {
        Console.WriteLine("the_crashed_run_is_the_one_explained");
        DateTime at = DateTime.Now.AddMinutes(-30);
        string d = Dir("prevrun");
        Log(d, "mirror_log.1.txt", new[] { L("09:00:00", "INFO", "phase1[guest]: rx 20/s"), L("09:00:10", "INFO", "vehicles: got in BigRig"),
                                          L("09:00:11", "INFO", "zombies: copy 12 hit by car") }, at.AddSeconds(-3));
        Log(d, "mirror_log.txt", new[] { L("09:40:00", "INFO", "SurrounSync 0.11.0 (protocol 47) starting"), L("09:40:01", "INFO", "SurrounSync ready.") }, DateTime.Now);
        Crash(d, "UECC-6", "Unhandled Exception: EXCEPTION_ACCESS_VIOLATION reading address 0x58", "SurrounDead_Win64_Shipping", at);
        var g = Run(d);
        Check(g.TimelineFrom.Contains("mirror_log.1.txt"), "after a restart, the run that crashed is explained");
        Check(g.Timeline.Count == 2 && g.Timeline[1].Contains("hit by car"), "the timeline is the last events before the crash, status lines left out");
        Check(g.Top != null && g.Top.Confidence == "possible" && g.Top.Cause.Contains("Unknown"), "no step info = cause stays unknown, confidence 'possible'");

        // restarted within 2 minutes: the new run's log is also "near" the crash, but it began after it
        DateTime ca = DateTime.Now.AddMinutes(-5);
        Func<int, string> t = s => ca.AddSeconds(s).ToString("HH:mm:ss");
        d = Dir("quickrestart");
        Log(d, "mirror_log.1.txt", new[] { L(t(-60), "INFO", "phase1[host]: rx 20/s"), L(t(-5), "INFO", "loot: open seen (init): BP_Zombie_Roamer_C") }, ca.AddSeconds(-5));
        Log(d, "mirror_log.txt", new[] { L(t(47), "INFO", "SurrounSync 0.12.0 (protocol 48) starting"), L(t(98), "INFO", "SurrounSync ready.") }, ca.AddSeconds(98));
        Crash(d, "UECC-8", "Unhandled Exception: EXCEPTION_ACCESS_VIOLATION reading address 0xffffffffffffffff", "UE4SS", ca);
        g = Run(d);
        Check(g.TimelineFrom.Contains("mirror_log.1.txt"), "a quick restart: the run that crashed is explained, not the new one");
        Check(g.Top != null && g.Top.Evidence.Any(x => x.Contains("5 s before the crash")), "the last line's gap is seconds, not a day");

        d = Dir("oldcrash");
        Log(d, "mirror_log.txt", new[] { L("09:40:00", "INFO", "SurrounSync ready.") }, DateTime.Now);
        Crash(d, "UECC-7", "GPU Crash dump Triggered", "SurrounDead_Win64_Shipping", DateTime.Now.AddDays(-2));
        g = Run(d);
        Check(g.Findings.Count == 1 && g.Top.Title == "No problem found in the logs", "a 2-day-old crash isn't blamed on this run");
        Check(g.Context.Any(c => c.Contains("older than")), "but it is mentioned");
    }

    static void MissingLogsAndQuietRuns()
    {
        Console.WriteLine("missing_logs_and_quiet_runs");
        string d = Dir("empty");
        var g = Run(d);
        Check(g.Missing.Any(m => m.Contains("mirror_log.txt") && m.Contains("missing")), "a missing log is reported, not invented");
        Check(g.Top.Title == "No problem found in the logs" && g.Top.Severity == "INFO", "nothing found = INFO, the player's message is the clue");
        string text = Diagnose.Text(g, null);
        Check(text.Contains("didn't describe what happened"), "no message is listed as missing information");
        Check(text.IndexOf("PLAYER SUMMARY") < text.IndexOf("DEVELOPER DIAGNOSTICS"), "player summary first, developer diagnostics second");
        g = Diagnose.Run(null, Path.Combine(d, "local"));
        Check(g.Missing.Any(m => m.Contains("game folder wasn't found")), "no game folder at all is handled");
    }

    static void SensitiveDataIsFiltered()
    {
        Console.WriteLine("sensitive_data_is_filtered");
        string user = Environment.UserName;
        // (a webhook's token is 68 characters: hidden as a long token; the connector names no webhook pattern of its
        // own, a stealer-like string to antivirus, GitHub #7)
        string hook = string.Concat(System.Linq.Enumerable.Repeat("Xy9_", 17));
        string raw = "webhook https://discord.com/api/webhooks/123456789012345678/" + hook + " and password=hunter2 token: abc123 " +
                     "mail me@example.com path C:\\Users\\" + user + "\\AppData\\x key " + new string('A', 60) +
                     " | bridge: password set | password cleared";
        string s = Diagnose.Scrub(raw);
        Check(!s.Contains(hook), "webhook addresses are hidden (their token)");
        Check(!s.Contains("hunter2") && !s.Contains("abc123"), "passwords and tokens are hidden");
        Check(!s.Contains("me@example.com"), "e-mail addresses are hidden");
        Check(user.Length < 2 || !s.Contains("\\Users\\" + user + "\\"), "the Windows user name is hidden in paths");
        Check(!s.Contains(new string('A', 60)), "long secrets are hidden");
        Check(s.Contains("password set") && s.Contains("password cleared"), "harmless status words stay readable");
    }

    static void ReportPackageAndDuplicates()
    {
        Console.WriteLine("report_package_and_duplicates");
        string d = Dir("package");
        Log(d, "mirror_log.txt", new[] { L("13:00:00", "INFO", "phase1[host]: rx 20/s"),
                                        L("13:00:01", "INFO", "save at C:\\Users\\" + Environment.UserName + "\\AppData\\Local\\SurrounDead"),
                                        L("13:00:02", "WARN", Tactical) }, DateTime.Now);
        // Create only trusts a folder that has the game program; without it it packs the real install's logs
        // (or none on a machine without the game, like CI)
        File.WriteAllText(Path.Combine(d, "win64", Game.Exe), "");
        string outDir = Path.Combine(d, "out");
        Directory.CreateDirectory(outDir);
        Report.OutDir = outDir;
        string err;
        string zip = Report.Create(Path.Combine(d, "win64"), out err, false, "My car vanished after I got out. pw=secret1");
        Check(zip != null && File.Exists(zip), "the report zip is made (" + (err ?? "ok") + ")");
        if (zip == null) return;
        using (var a = ZipFile.OpenRead(zip))
        {
            var names = a.Entries.Select(e => e.FullName).ToList();
            Check(names.Contains("report.txt") && names.Contains("message.txt") && names.Contains("game/mirror_log.txt"), "report.txt, message.txt and the log are packed");
            string rep = new StreamReader(a.GetEntry("report.txt").Open()).ReadToEnd();
            Check(rep.Contains("PLAYER SUMMARY") && rep.Contains("DEVELOPER DIAGNOSTICS") && rep.Contains("SYSTEM DETAILS"), "report.txt has both levels and the old system details");
            Check(rep.Contains("Your message: My car vanished") && !rep.Contains("secret1"), "the message is included, its password hidden");
            var entry = a.GetEntry("game/mirror_log.txt");
            string log = entry == null ? "" : new StreamReader(entry.Open()).ReadToEnd();
            Check(log.Contains("phase1[host]: rx 20/s"), "the packed log is the given game folder's, not another install's");
            Check(Environment.UserName.Length < 2 || !log.Contains("\\Users\\" + Environment.UserName + "\\"), "packed logs are scrubbed");
        }
        var g = Run(d);
        string post = Report.Post(g, "hi");
        Check(post.StartsWith("**Message:** hi") && post.Contains("**What happened:**") && post.Length < 4000, "the Discord post leads with the message and the plain summary");

        string last = Path.Combine(Release.AppDir, "last_report.txt");
        string keep = File.Exists(last) ? File.ReadAllText(last) : null;
        try
        {
            Report.Remember(g.Fingerprint);
            string e1, e2;
            Check(Report.Duplicate(g.Fingerprint, "", out e1) && e1.Contains("already sent"), "the same report within 15 min isn't sent twice");
            Check(!Report.Duplicate(g.Fingerprint, "new detail", out e2), "but it is when the player adds a message");
            Check(!Report.Duplicate(g.Fingerprint + "x", "", out e2), "and a different problem is always sent");
        }
        finally { if (keep != null) File.WriteAllText(last, keep); else File.Delete(last); }
    }

    static void PerformanceIsBounded()
    {
        Console.WriteLine("performance_is_bounded");
        string d = Dir("big");
        var lines = new List<string>(200000);
        var r = new Random(1);
        for (int i = 0; i < 200000; i++)
        {
            int k = i % 10;
            lines.Add(k == 0 ? L("14:00:00", "WARN", Tactical) : k == 1 ? L("14:00:00", "ERROR", "loot: odd thing number " + r.Next() + " in box " + r.Next())
                : k == 2 ? L("14:00:00", "WARN", "unique warning text variant " + (char)('a' + r.Next(26)) + (char)('a' + r.Next(26)) + (char)('a' + r.Next(26)))
                : L("14:00:00", "INFO", Status));
        }
        Log(d, "mirror_log.txt", lines, DateTime.Now);
        var sw = Stopwatch.StartNew();
        var g = Run(d);
        sw.Stop();
        Console.WriteLine("       200000 log lines (~" + new FileInfo(Path.Combine(d, "win64", "mirror_log.txt")).Length / 1048576 + " MB) diagnosed in " + sw.ElapsedMilliseconds + " ms");
        Check(g.Groups.Count <= 200, "distinct problem groups are capped (" + g.Groups.Count + ")");
        Check(g.Timeline.Count <= 25, "the timeline is bounded");
        Check(sw.ElapsedMilliseconds < 15000, "a huge log is diagnosed in reasonable time");
    }

    // a guest's game froze 7 times with no crash report (2026-10-27): a report made while the game hangs says so, with
    // its threads' CPU and the memory left - no dump of the game's memory (antivirus counts that against the connector)
    static void FrozenGameGetsAHangNote()
    {
        Console.WriteLine("frozen_game_gets_a_hang_note");
        string self = Process.GetCurrentProcess().MainModule.FileName;
        var p = Process.Start(new ProcessStartInfo(self, "--hang") { UseShellExecute = false });
        try
        {
            bool hung = false;
            for (int i = 0; i < 60 && !hung; i++) { System.Threading.Thread.Sleep(250); p.Refresh(); hung = p.MainWindowHandle != IntPtr.Zero && !p.Responding; }
            Check(hung, "the stand-in game window stops responding");
            Report.HangProcess = Path.GetFileNameWithoutExtension(self);
            string d = Dir("hang");
            Log(d, "mirror_log.txt", new[] { L("13:00:00", "INFO", "session: checkpoint save (items changed hands)") }, DateTime.Now);
            string outDir = Path.Combine(d, "out");
            Directory.CreateDirectory(outDir);
            Report.OutDir = outDir;
            string err;
            string zip = Report.Create(Path.Combine(d, "win64"), out err, false, null);
            Check(zip != null, "the report is made (" + (err ?? "ok") + ")");
            if (zip == null) return;
            using (var a = ZipFile.OpenRead(zip))
            {
                var note = a.GetEntry("hang/hang.txt");
                string text = note != null ? new StreamReader(note.Open()).ReadToEnd() : "";
                Check(text.Contains("not responding") && text.Contains("busiest") && text.Contains("commit"),
                    "hang.txt says the game wasn't responding, with CPU per thread and memory (" + text.Trim() + ")");
                var hangs = a.Entries.Where(e => e.FullName.StartsWith("hang/")).Select(e => e.FullName).ToList();
                // (crash/*.dmp may come along: the game's own crash minidumps, read from its crash folder)
                Check(hangs.Count == 1 && hangs[0] == "hang/hang.txt",
                    "only the frozen process is noted, and it isn't dumped (" + string.Join(", ", hangs) + ")");
            }
        }
        finally
        {
            try { p.Kill(); } catch { }
            Report.HangProcess = "SurrounDead-Win64-Shipping";
        }
    }

    // the bridge's game watch catches a freeze by itself: CPU per thread + memory at 8 s (no dump), a freeze finding in the report
    static void GameWatchCatchesAFreeze()
    {
        Console.WriteLine("game_watch_catches_a_freeze");
        string self = Process.GetCurrentProcess().MainModule.FileName;
        string d = Dir("watch");
        GameWatch.HangDirOverride = Path.Combine(d, "hangs");
        var lines = new List<string>();
        var p = Process.Start(new ProcessStartInfo(self, "--hang") { UseShellExecute = false });
        GameWatch.StartingS = 0;   // (the frozen process is seconds old: not "while the game starts" here)
        try
        {
            new GameWatch(m => { lock (lines) lines.Add(m); }, Path.GetFileNameWithoutExtension(self)).Start();
            var until = DateTime.Now.AddSeconds(40);
            while (DateTime.Now < until && !Directory.Exists(GameWatch.HangDirOverride)) System.Threading.Thread.Sleep(500);
            System.Threading.Thread.Sleep(1000);
            string[] dumps = Directory.Exists(GameWatch.HangDirOverride) ? Directory.GetFiles(GameWatch.HangDirOverride, "hang-*.dmp") : new string[0];
            string[] notes = Directory.Exists(GameWatch.HangDirOverride) ? Directory.GetFiles(GameWatch.HangDirOverride, "hang-*.txt") : new string[0];
            string all; lock (lines) all = string.Join("\n", lines);
            Check(all.Contains("watch: the game stopped responding"), "the watch notices the frozen window");
            Check(dumps.Length == 0 && notes.Length == 1, "a note is written by itself after 8 s, no dump of the game (" + notes.Length + ", " + dumps.Length + ")");
            string note = notes.Length > 0 ? File.ReadAllText(notes[0]) : "";
            Check(note.Contains("busiest") && note.Contains("commit"), "the note has CPU per thread and memory (" + note.Trim() + ")");
            Check(all.Contains("watch: game ") && all.Contains("MB private"), "a health line is logged");
            var dg = Diagnose.Run(null, Path.Combine(d, "nolocal"));
            var fr = dg.Findings.FirstOrDefault(f => f.Category == "Freeze");
            Check(fr != null && fr.Severity == "CRITICAL" && fr.Evidence.Any(e => e.Contains("busiest")), "the report leads with the freeze and its CPU note");
        }
        finally
        {
            try { p.Kill(); } catch (InvalidOperationException) { }
            GameWatch.HangDirOverride = noHangs;
            GameWatch.StartingS = 60;
        }
        string ring = Path.Combine(d, "steps.txt");
        File.WriteAllText(ring, "66 21:20:19 812.400 session".PadRight(99) + "\n" + "65 21:20:19 812.390 zombies".PadRight(99) + "\n" + "garbage\n");
        string steps = Report.RecentSteps(ring);
        Check(steps != null && steps.IndexOf("zombies") < steps.IndexOf("session") && !steps.Contains("garbage"), "recent steps come out oldest first");
        Check(Diagnose.NewestStep(File.ReadAllText(ring)) == "21:20:19 session" && Diagnose.NewestStep("(note)\n") == null,
            "the ring's newest step is its highest number, as '<time> <step>'");
    }

    // report 2026-10-31 00:49 (and 20:32, 22:47): the mod starts the bridge while the game boots, the watch's first
    // look found the window not answering 10 s into the game's start (4 s, before the main menu), and the report led
    // with "The game stopped responding" every time. A stall that early is the game starting.
    static void StallWhileTheGameStarts()
    {
        Console.WriteLine("stall_while_the_game_starts");
        string self = Process.GetCurrentProcess().MainModule.FileName;
        string d = Dir("starting");
        GameWatch.HangDirOverride = Path.Combine(d, "hangs");
        var lines = new List<string>();
        var p = Process.Start(new ProcessStartInfo(self, "--hang") { UseShellExecute = false });
        try
        {
            new GameWatch(m => { lock (lines) lines.Add(m); }, Path.GetFileNameWithoutExtension(self)).Start();
            string seen = null;
            var until = DateTime.Now.AddSeconds(20);
            while (DateTime.Now < until && seen == null)
            {
                System.Threading.Thread.Sleep(500);
                lock (lines) seen = lines.FirstOrDefault(l => l.Contains("watch: the game stopped responding"));
            }
            Check(seen != null && seen.Contains(GameWatch.WhileStarting), "a stall in a process seconds old is marked as the game starting (" + seen + ")");
        }
        finally
        {
            try { p.Kill(); } catch (InvalidOperationException) { }
            GameWatch.HangDirOverride = noHangs;
        }

        // the guest's own lines, as the new watch writes them: no freeze finding
        string w = " " + GameWatch.WhileStarting;
        File.WriteAllLines(Path.Combine(d, "local", "mirror_bridge.log"), new[] {
            "00:44:08 bridge idle up - my id 7656, folder x, looking for a Steam friend",
            "00:44:08 watch: the game stopped responding" + w + " - RAM 3.8/15.9 GB free, commit 17.8 of 23.7 GB used",
            "00:44:12 watch: the game responds again after 4 s" + w });
        var g = Run(d);
        Check(!g.Findings.Any(f => f.Category == "Freeze"), "a short stall while the game starts is no freeze finding ("
            + string.Join(" / ", g.Findings.Select(f => f.Title)) + ")");

        // one of 8 s+ while starting is a slow start (with its note); a later stall is still a freeze
        GameWatch.HangDirOverride = Path.Combine(d, "hangs2");
        Directory.CreateDirectory(GameWatch.HangDirOverride);
        File.WriteAllText(Path.Combine(GameWatch.HangDirOverride, "hang-20261031-004416-1.txt"), "frozen 8 s" + w + " | busiest: #1 900 ms\r\n");
        File.AppendAllLines(Path.Combine(d, "local", "mirror_bridge.log"), new[] {
            "00:50:00 watch: the game stopped responding - RAM 2.0/15.9 GB free, commit 22.2 of 23.7 GB used",
            "00:50:03 watch: the game responds again after 3 s" });
        try
        {
            g = Run(d);
            var start = Find(g, "took a long time to start");
            var fr = g.Findings.FirstOrDefault(f => f.Category == "Freeze");
            Check(start != null && start.Severity == "MINOR" && start.Evidence.Any(e => e.Contains("busiest")), "a hang of 8 s+ while starting is a slow start with its note");
            Check(fr != null && fr.Severity == "MINOR" && fr.Count == 2 && !fr.Evidence.Any(e => e.Contains(GameWatch.WhileStarting)),
                "a stall after the start is still a freeze, without the start's lines (" + (fr == null ? "none" : fr.Count + "x") + ")");
            Check(fr != null && !fr.Cause.Contains("dump in hang/"), "a short stall's cause doesn't point to a dump it doesn't have");
        }
        finally { GameWatch.HangDirOverride = noHangs; }
    }

    // report 2026-12-02: the connector's "slow disk" lines (real ones) each sat inside a game stall; the report names them
    static void SlowDiskIsNamed()
    {
        Console.WriteLine("slow_disk_is_named");
        string d = Dir("slowdisk");
        string bl = Path.Combine(d, "local", "mirror_bridge.log");
        File.WriteAllLines(bl, new[] {
            "20:16:44 slow disk: writing mirror_index_from2.txt took 845 ms (antivirus or a busy disk?) - the link keeps running, only file updates wait",
            "20:21:47 slow disk: writing mirror_link_guest.txt took 1033 ms (antivirus or a busy disk?) - the link keeps running, only file updates wait",
            "20:22:02 loop stuck in blob send for 4.376 s" });
        var g = Run(d);
        var f = Find(g, "held SurrounSync's files");
        Check(f != null && f.Count == 2 && f.Severity == "MINOR" && f.What.Contains("worst 1033 ms") && f.Evidence.Count == 2,
            "two slow disk lines are one MINOR finding with the worst time (" + (f == null ? "none" : f.Count + "x " + f.Severity + " " + f.What) + ")");
        var more = new List<string>();
        for (int i = 0; i < 7; i++) more.Add("21:0" + i + ":00 slow disk: writing mirror_lobby.txt took " + (600 + i) + " ms (antivirus or a busy disk?)");
        File.AppendAllLines(bl, more);
        g = Run(d);
        f = Find(g, "held SurrounSync's files");
        Check(f != null && f.Count == 9 && f.Severity == "ERROR" && f.Evidence.Count == 5 && f.Evidence[4].Contains("606 ms"),
            "nine minutes of them are an ERROR with the newest five as evidence (" + (f == null ? "none" : f.Count + "x " + f.Severity) + ")");
        File.SetLastWriteTime(bl, DateTime.Now.AddHours(-5));
        Check(Find(Run(d), "held SurrounSync's files") == null, "an old connector log's lines aren't this session's");
        File.WriteAllLines(bl, new[] { "20:00:00 bridge idle up - my id 7656" });
        Check(Find(Run(d), "held SurrounSync's files") == null, "no slow disk line, no finding");
    }

    // audit N35/N36/N4: a friend's game freeze is named as such, the peer name has no state word, a load isn't a freeze
    static void PeerFreezeLoadAndPeerName()
    {
        Console.WriteLine("peer_freeze_load_and_peer_name");
        string d = Dir("peerfreeze");
        // (real line shapes, kit 2026-10-27: "last rx" on the link line is the connector's heartbeat - it stays low
        // through a game freeze; the game data's age is on the phase1[host] line)
        string lk = "phase1: link bridge host: me 7656, peer K3YBOARD32 (7657), last rx {0} s, pkts tx 1 rx 1, KB tx 0 rx 0, blobs tx 0 rx 0 peer_hb {0} peer_game {1} at 1793094228 rtt 300 ms";
        string gd = "phase1[host]: rx {0}/s, last {1}s ago | ghost {2} | zombies: sending 0 zombie(s)";
        Log(d, "mirror_log.txt", new[] {
            // a normal leave: their ghost goes at once, their game at home keeps sending
            L("03:10:10", "INFO", string.Format(lk, "0.0", "alive")), L("03:10:10", "INFO", string.Format(gd, "22.0", "0.99", "none")),
            L("03:10:15", "INFO", string.Format(lk, "0.4", "alive")), L("03:10:15", "INFO", string.Format(gd, "0.0", "5.99", "none")),
            L("03:10:20", "INFO", string.Format(lk, "0.4", "alive")), L("03:10:20", "INFO", string.Format(gd, "4.6", "0.03", "none")),
            // joined again, then their game froze for good and closed
            L("03:20:10", "INFO", string.Format(lk, "0.1", "alive")), L("03:20:10", "INFO", string.Format(gd, "27.4", "0.00", "host 2 m from you")),
            L("03:20:35", "WARN", "phase1: no data from the other game for 10 s (paused, loading or closed)"),
            L("03:20:40", "INFO", string.Format(lk, "0.3", "alive")), L("03:20:40", "INFO", string.Format(gd, "0.0", "25.45", "host 2 m from you")),
            L("03:20:45", "INFO", string.Format(lk, "0.3", "alive")), L("03:20:45", "INFO", string.Format(gd, "0.0", "30.45", "host 2 m from you")),
            L("03:21:10", "INFO", string.Format(lk, "-1.0", "gone")), L("03:21:10", "INFO", string.Format(gd, "0.0", "55.46", "host 2 m from you")),
        }, DateTime.Now);
        File.WriteAllText(Path.Combine(d, "local", "mirror_lobby.txt"), "peer 7657 ap connected\n");
        GameWatch.HangDirOverride = Path.Combine(d, "hangs");
        Directory.CreateDirectory(GameWatch.HangDirOverride);
        File.WriteAllText(Path.Combine(GameWatch.HangDirOverride, "hang-20261027-030000-1.txt"),
            "frozen 9 s " + GameWatch.DuringLoad + " | busiest: #1 900 ms\r\n");
        try
        {
            var g = Run(d);
            var pf = Find(g, "other player's game froze");
            Check(pf != null && pf.Count == 1 && pf.What.Contains("1x it then closed"), "the friend's game freeze (then close) is named");
            Check(g.Context.Any(c => c.Contains("other player: ap") && !c.Contains("ap connected")), "the lobby name has no state word");
            Check(Find(g, "world load took") != null && Find(g, "The game froze") == null, "a hang during a world load is a slow load, not a freeze");
        }
        finally { GameWatch.HangDirOverride = noHangs; }
    }

    // 3-4 players: every other player's module copy logs its own link line + game-data line, interleaved. One
    // friend frozen 15 s while the other plays on is one freeze, not one per status round.
    static void PeerFreezeWithSeveralPlayers()
    {
        Console.WriteLine("peer_freeze_with_several_players");
        string d = Dir("peerfreeze3");
        string lk = "phase1: link bridge host: me 7656, peer {0} ({1}), last rx 0.1 s, pkts tx 1 rx 1, KB tx 0 rx 0, blobs tx 0 rx 0 peer_hb 0.2 peer_game alive at 1793094228 rtt 30 ms";
        string gd = "phase1[host]: rx {0}/s, last {1}s ago | ghost host 3 m from you | zombies: sending 0 zombie(s)";
        var lines = new List<string>();
        int s = 0;
        foreach (var age in new[] { "0.01", "22.40", "27.40", "32.40", "0.02" })
        {
            string t = "04:00:" + (10 + s * 5).ToString("00");
            lines.Add(L(t, "INFO", string.Format(lk, "Anna", 7657))); lines.Add(L(t, "INFO", string.Format(gd, age == "0.01" || age == "0.02" ? "27.0" : "0.0", age)));
            lines.Add(L(t, "INFO", string.Format(lk, "Ben", 7658))); lines.Add(L(t, "INFO", string.Format(gd, "26.8", "0.03")));
            s++;
        }
        Log(d, "mirror_log.txt", lines.ToArray(), DateTime.Now);
        var g = Run(d);
        var pf = Find(g, "other player's game froze");
        Check(pf != null && pf.Count == 1, "one friend's freeze is counted once while another plays on (" + (pf == null ? "none" : pf.Count + "x: " + string.Join(" / ", pf.Evidence)) + ")");
    }

    // The bridge's game check (GameGone): only the game started from its own install counts (the kit runs two)
    static void OwnGameIsTheOneFromItsInstall()
    {
        Console.WriteLine("own game from its install:");
        var me = Process.GetCurrentProcess();
        string name = me.ProcessName, mine = Path.GetDirectoryName(me.MainModule.FileName);
        string other = Path.Combine(Dir("otherinstall"), "win64");
        File.WriteAllBytes(Path.Combine(other, name + ".exe"), new byte[] { 77, 90 });
        Check(Game.RunningFrom(name, mine), "the game from my install runs");
        Check(!Game.RunningFrom(name, other), "a game of that name from the other install isn't mine");
        Check(Game.RunningFrom(name, Path.Combine(root, "nogamehere")), "a folder without the game in it matches by name");
        Check(Game.RunningFrom(name, null), "no folder matches by name");
        Check(!Game.RunningFrom("surrounsync-no-such-process", mine), "no game running");
    }

    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    static extern int PssCaptureSnapshot(IntPtr process, int flags, int contextFlags, out IntPtr snapshot);
    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    static extern int PssFreeSnapshot(IntPtr process, IntPtr snapshot);

    // Windows' crash copy of a game (Error Reporting's VA clone: same name, no threads, 2026-11-03 PID 15408) is no game
    static void CrashCopyIsNotTheGame()
    {
        Console.WriteLine("crash copy is not the game:");
        string d = Dir("crashcopy"), name = "ssgame_" + Guid.NewGuid().ToString("N").Substring(0, 10);
        File.Copy(Process.GetCurrentProcess().MainModule.FileName, Path.Combine(d, name + ".exe"));
        var p = Process.Start(new ProcessStartInfo(Path.Combine(d, name + ".exe"), "--sleep") { UseShellExecute = false, CreateNoWindow = true });
        IntPtr snap = IntPtr.Zero;
        try
        {
            System.Threading.Thread.Sleep(300);
            Check(Game.RunningFrom(name, d), "the live game counts");
            int r = PssCaptureSnapshot(p.Handle, 1, 0, out snap);   // PSS_CAPTURE_VA_CLONE
            Check(r == 0, "clone made (" + r + ")");
            p.Kill();
            p.WaitForExit(10000);
            Check(Process.GetProcessesByName(name).Length == 1, "the clone is listed under the game's name (what kept the helper up)");
            Check(!Game.RunningFrom(name, d) && !Game.RunningFrom(name, null), "...but isn't the game, by folder or by name");
        }
        finally
        {
            if (snap != IntPtr.Zero) PssFreeSnapshot(Process.GetCurrentProcess().Handle, snap);
            if (!p.HasExited) p.Kill();
        }
    }

    // the full report goes to the Realm server's store: never from a test build unless a local store is named
    // (SURROUNSYNC_TEST_REPORT_STORE, a `wrangler dev` of realms-backend: test-report.py --store <url>)
    static void FullReportIsStored()
    {
        Console.WriteLine("FullReportIsStored");
        string store = Environment.GetEnvironmentVariable("SURROUNSYNC_TEST_REPORT_STORE");
        string d = Dir("store"), zip = Path.Combine(d, "r.zip"), err;
        using (var z = ZipFile.Open(zip, ZipArchiveMode.Create))
        using (var w = new StreamWriter(z.CreateEntry("report.txt").Open())) w.Write("hello");
        Environment.SetEnvironmentVariable("SURROUNSYNC_TEST_REPORT_STORE", null);
        Check(Report.Store(zip, "ERROR", out err) == null && err == "no report store", "a test build without a local store stores nowhere (" + err + ")");
        if (string.IsNullOrEmpty(store)) { Console.WriteLine("  (no local store given: the upload itself not run)"); return; }
        Environment.SetEnvironmentVariable("SURROUNSYNC_TEST_REPORT_STORE", store);
        string name = Report.Store(zip, "ERROR", out err);
        Check(name != null && name.Contains("-ERROR-"), "the zip is stored and named (" + (name ?? err) + ")");
        string bad = Path.Combine(d, "bad.zip");
        File.WriteAllBytes(bad, Encoding.ASCII.GetBytes("this is not a zip file at all, really not"));
        Check(Report.Store(bad, "ERROR", out err) == null && err == "the report store answered 400", "a file that isn't a zip is refused (" + err + ")");
        Check(Report.Store(zip, "WHATEVER", out err) != null, "an unknown level goes as INFO (" + err + ")");

        // the Discord post is made by the server (its own webhook, a secret); the connector sends the summary with the
        // token its upload got. SURROUNSYNC_TEST_REPORT_HOOK_PORT: the server's REPORT_WEBHOOK is
        // http://127.0.0.1:<port>/hook, and a stand-in Discord here answers it
        string post;
        name = Report.Store(zip, "ERROR", out err, out post);
        Check(name != null && post != null && post.Length >= 32, "the upload gives a post token (" + (name ?? err) + ")");
        Check(!Report.PostSummary(name ?? "x", new string('A', 32), "Freeze", "froze", "Bob", out err) && err == "the report server answered 403",
            "a wrong token posts nothing (" + err + ")");
        int port;
        if (!int.TryParse(Environment.GetEnvironmentVariable("SURROUNSYNC_TEST_REPORT_HOOK_PORT"), out port))
        {
            Console.WriteLine("  (no stand-in Discord given: the post itself not checked)");
            return;
        }
        var hook = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, port);
        hook.Start();
        string got = null;
        var t = new System.Threading.Thread(() =>
        {
            try
            {
                using (var c = hook.AcceptTcpClient())
                using (var s = c.GetStream())
                {
                    var buf = new MemoryStream();
                    var b = new byte[65536];
                    int head = -1, len = 0;
                    while (head < 0 || buf.Length < head + len)
                    {
                        int n = s.Read(b, 0, b.Length);
                        if (n <= 0) break;
                        buf.Write(b, 0, n);
                        string txt = Encoding.UTF8.GetString(buf.ToArray());
                        if (head < 0 && (head = txt.IndexOf("\r\n\r\n")) >= 0)
                        {
                            head += 4;
                            var m = System.Text.RegularExpressions.Regex.Match(txt, "(?i)content-length:\\s*(\\d+)");
                            len = m.Success ? int.Parse(m.Groups[1].Value) : 0;
                        }
                    }
                    got = Encoding.UTF8.GetString(buf.ToArray());
                    var ok = Encoding.ASCII.GetBytes("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    s.Write(ok, 0, ok.Length);
                }
            }
            catch (Exception e) { got = "stand-in failed: " + e.Message; }
        });
        t.Start();
        bool posted = Report.PostSummary(name, post, "Freeze \"7\"", "**What happened:** froze\nline 2", "Bob (76561190000000002)", out err);
        t.Join(15000);
        hook.Stop();
        Check(posted && err == null, "the right token: the server posts it (" + err + ")");
        Check(got != null && got.Contains("\"title\":\"Freeze \\\"7\\\"\"") && got.Contains("froze\\nline 2") && got.Contains("Bob")
            && got.Contains("steamcommunity.com/profiles/76561190000000002") && got.Contains(name),
            "Discord gets the summary sent from here, the stored name and the Steam link");
        Check(!Report.PostSummary(name, post, "Freeze", "froze", "Bob", out err) && err == "the report server answered 409",
            "posted once only (" + err + ")");
    }

    // Report 2026-12-27 (DBG-20261227-003): on a PC whose IPv6 leads nowhere .NET waited 21 s for each of the server's
    // two IPv6 addresses. 192.0.2.1 (reserved for documentation) never answers; localhost is ::1 and then 127.0.0.1,
    // where only the second has a server.
    static void AddressesThatDontAnswerAreSkipped()
    {
        Console.WriteLine("AddressesThatDontAnswerAreSkipped");
        var l = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
        l.Start();
        int port = ((System.Net.IPEndPoint)l.LocalEndpoint).Port;
        new System.Threading.Thread(() =>
        {
            for (;;)
            {
                try
                {
                    using (var c = l.AcceptTcpClient())
                    using (var s = c.GetStream())
                    {
                        if (s.Read(new byte[4096], 0, 4096) <= 0) continue;   // (the check itself: connects and closes)
                        var ok = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok");
                        s.Write(ok, 0, ok.Length);
                    }
                }
                catch (IOException) { continue; }
                catch (Exception) { return; }   // (stopped)
            }
        }) { IsBackground = true }.Start();
        var local = System.Net.IPAddress.Loopback;
        var never = System.Net.IPAddress.Parse("192.0.2.1");
        var w = Stopwatch.StartNew();
        var dead = Reach.Dead(new[] { never, local }, port);
        Check(dead.Count == 1 && dead.Contains("192.0.2.1") && w.ElapsedMilliseconds < 3000,
            "the address that never answers is known after " + w.ElapsedMilliseconds + " ms, not 21 s (" + string.Join(" ", dead) + ")");
        dead = Reach.Dead(new[] { local, local }, port);
        Check(dead.Count == 0, "all answer: none is skipped");
        w.Restart();
        dead = Reach.Dead(new[] { never, System.Net.IPAddress.Parse("192.0.2.2") }, port);
        Check(dead.Count == 0 && w.ElapsedMilliseconds < 8000, "none answers: none is skipped, the call says itself what is wrong (" + w.ElapsedMilliseconds + " ms)");
        Check(Reach.Dead(new[] { never }, port).Count == 0, "a server with one address isn't checked");
        var said = new List<string>();
        Reach.Log = said.Add;
        string url = "http://localhost:" + port + "/";
        long first = Ask(url), second = Ask(url);
        bool six = System.Net.Dns.GetHostAddresses("localhost").Length > 1;
        Check(first >= 0 && second >= 0 && second < 1000, "a call reaches the address that answers, the next one at once (" + first + " ms, " + second + " ms)");
        Check(!six || (said.Count == 1 && said[0].Contains("1 of the server's 2 addresses") && said[0].Contains("IPv6 only")),
            "...and the log names it once (" + string.Join(" / ", said) + ")");
        Reach.Forget(url);
        Ask(url);
        Check(!six || said.Count == 2, "after a call that got no answer the addresses are checked again (" + said.Count + ")");
        said.Clear();
        for (int i = 0; i < 3; i++) Reach.Create("http://no-such-host.invalid/");
        Check(said.Count == 1 && said[0].Contains("couldn't check"), "offline: said once, not with every call (" + said.Count + ")");
        Reach.Log = null;
        l.Stop();
    }

    static long Ask(string url)
    {
        var w = Stopwatch.StartNew();
        var req = Reach.Create(url);
        req.KeepAlive = false;
        req.Timeout = 15000;
        try
        {
            using (var resp = req.GetResponse())
            using (var r = new StreamReader(resp.GetResponseStream()))
                return r.ReadToEnd() == "ok" ? w.ElapsedMilliseconds : -1;
        }
        catch (System.Net.WebException e) { Console.WriteLine("  (" + e.Message + ")"); return -1; }
    }

    static int Main(string[] args)
    {
        if (args.Length > 0 && args[0] == "--sleep") { System.Threading.Thread.Sleep(20000); return 0; }
        if (args.Length > 0 && args[0] == "--hang")
        {
            var f = new System.Windows.Forms.Form();
            f.Show();
            System.Threading.Thread.Sleep(120000);
            return 0;
        }
        root = Path.Combine(Path.GetTempPath(), "surrounsync-test-report");
        Directory.CreateDirectory(root);
        noHangs = Path.Combine(Dir("nohangs"), "hangs");
        GameWatch.HangDirOverride = noHangs;
        var tests = new Action[] { RepeatedErrorsAreGroupedAndExplained, VersionMismatchSaveSafetyAndConnection, PartnerLogsAreInTheReport, BridgeThatNeverCameUpIsNamed,LeftoverCoopSaveIsNotCritical, CrashesAreExplainedWithTheModStep,
                                   TheCrashedRunIsTheOneExplained, MissingLogsAndQuietRuns, SensitiveDataIsFiltered, ReportPackageAndDuplicates,
                                   PerformanceIsBounded, FrozenGameGetsAHangNote, GameWatchCatchesAFreeze, StallWhileTheGameStarts, SlowDiskIsNamed, PeerFreezeLoadAndPeerName, PeerFreezeWithSeveralPlayers, OwnGameIsTheOneFromItsInstall, CrashCopyIsNotTheGame, FullReportIsStored, AddressesThatDontAnswerAreSkipped };
        foreach (var t in tests)
        {
            try { t(); }
            catch (Exception e) { failed++; Console.WriteLine("  FAIL " + t.Method.Name + " raised " + e); }
        }
        try { Directory.Delete(root, true); } catch { }
        Console.WriteLine();
        Console.WriteLine(failed == 0 ? "ALL PASSED" : failed + " FAILED");
        return failed == 0 ? 0 : 1;
    }
}
