// Shared by the bridge and the setup: finding the game, release info, and bug reports.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

namespace SurrounSyncShared
{
    // Requests to the Realm server. .NET tries a server's addresses one after another and waits 21 s for one that never
    // answers (measured 2026-12-29). On a PC whose IPv6 is set up but leads nowhere the server's two IPv6 addresses come
    // first: every call that gives up after 20 s failed, a report upload took 44 s (DBG-20261227-003). So all addresses
    // are tried at once before the first call, and the ones that don't answer while another does are skipped.
    // Not for the game thread: the first call waits for the check.
    public static class Reach
    {
        const int WAIT = 5000, GRACE = 1000, KEEP = 600000;   // ms: for a first answer, for the others after it, how long it counts
        sealed class Known { public int At; public HashSet<string> Dead; }
        static readonly Dictionary<string, Known> known = new Dictionary<string, Known>();
        public static Action<string> Log;
        static volatile string lastError;

        public static HttpWebRequest Create(string url)
        {
            var req = (HttpWebRequest)WebRequest.Create(url);
            // (failed: the request goes out as .NET does it, and says itself what is wrong)
            try { Prepare(req); lastError = null; }
            catch (Exception e)
            {
                // (once until it changes: offline, the message of the day asks every minute)
                if (e.Message != lastError && Log != null) Log("network: couldn't check the server's addresses: " + e.Message);
                lastError = e.Message;
            }
            return req;
        }

        // no answer from that server: the network may have changed, the next call checks again
        public static void Forget(string url)
        {
            Uri u;
            if (Uri.TryCreate(url, UriKind.Absolute, out u)) lock (known) known.Remove(u.Host);
        }

        static void Prepare(HttpWebRequest req)
        {
            Uri u = req.RequestUri;
            IPAddress ip;
            if (IPAddress.TryParse(u.Host.Trim('[', ']'), out ip)) return;
            if (req.Proxy != null && !req.Proxy.IsBypassed(u)) return;   // (the proxy makes the connection)
            Known k;
            lock (known) known.TryGetValue(u.Host, out k);
            if (k == null || unchecked(Environment.TickCount - k.At) > KEEP)
            {
                var all = Dns.GetHostAddresses(u.Host);
                k = new Known { Dead = Dead(all, u.Port), At = Environment.TickCount };
                lock (known) known[u.Host] = k;
                if (k.Dead.Count > 0 && Log != null)
                    Log("network: " + k.Dead.Count + " of the server's " + all.Length + " addresses don't answer on this PC ("
                        + (OnlyV6(k.Dead) ? "IPv6 only" : "not only IPv6") + ") - skipped");
            }
            if (k.Dead.Count > 0) req.ServicePoint.BindIPEndPointDelegate = Skip;
        }

        static bool OnlyV6(IEnumerable<string> dead)
        {
            foreach (var a in dead) if (a.IndexOf(':') < 0) return false;
            return true;
        }

        // (.NET goes on to the next address when this throws)
        static IPEndPoint Skip(ServicePoint sp, IPEndPoint remote, int retry)
        {
            Known k;
            lock (known) known.TryGetValue(sp.Address.Host, out k);
            if (k != null && k.Dead.Contains(remote.Address.ToString())) throw new InvalidOperationException("this address doesn't answer on this PC");
            return null;
        }

        // Which of a server's addresses don't answer while another one does. None answers: none of them, so nothing is skipped.
        public static HashSet<string> Dead(IPAddress[] all, int port)
        {
            var dead = new HashSet<string>();
            if (all.Length < 2) return dead;
            object gate = new object();
            var up = new HashSet<string>();
            int done = 0;
            var socks = new List<Socket>();
            foreach (var a in all)
            {
                IPAddress addr = a;
                try
                {
                    var s = new Socket(addr.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
                    socks.Add(s);
                    s.BeginConnect(new IPEndPoint(addr, port), r =>
                    {
                        bool ok = false;
                        try { s.EndConnect(r); ok = true; }
                        catch (Exception) { ok = false; }   // (refused, no route, or closed below)
                        lock (gate) { if (ok) up.Add(addr.ToString()); done++; Monitor.PulseAll(gate); }
                    }, null);
                }
                catch (Exception) { lock (gate) done++; }   // (no IPv6 on this PC: it won't answer)
            }
            var w = Stopwatch.StartNew();
            long first = -1;
            lock (gate)
            {
                while (done < all.Length)
                {
                    if (first < 0 && up.Count > 0) first = w.ElapsedMilliseconds;
                    long left = (first < 0 ? WAIT : first + GRACE) - w.ElapsedMilliseconds;
                    if (left <= 0) break;
                    Monitor.Wait(gate, (int)left);
                }
                if (up.Count > 0) foreach (var a in all) if (!up.Contains(a.ToString())) dead.Add(a.ToString());
            }
            foreach (var s in socks) s.Close();
            return dead;
        }
    }

    public static class Release
    {
        public const string Repo = "SYMPLYSCK/SurrounSync";
        public const string SetupName = "SurrounSyncSetup.exe";

        public static string AppDir
        {
            get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SurrounSync"); }
        }

        // Installed by the SurrounDead Mod Launcher (github.com/Fabinext/SurrounDead-ModLauncher): its record
        // %LOCALAPPDATA%\SDModLauncher\installed\surrounsync.json names the game folder and the version it put there.
        // The launcher updates SurrounSync itself; our setup run over its files would leave its file list wrong.
        public static bool ByLauncher(string gameRoot, string version)
        {
            return ByLauncher(gameRoot, version, Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "SDModLauncher", "installed", "surrounsync.json"));
        }

        public static bool ByLauncher(string gameRoot, string version, string f)
        {
            try
            {
                if (!File.Exists(f)) return false;
                string s = File.ReadAllText(f);
                var root = Regex.Match(s, "\"GameRoot\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
                var ver = Regex.Match(s, "\"Version\"\\s*:\\s*\"([^\"]*)\"");
                if (!root.Success || !ver.Success || ver.Groups[1].Value != version) return false;
                string r = Path.GetFullPath(Regex.Unescape(root.Groups[1].Value)).TrimEnd('\\');
                return string.Equals(r, Path.GetFullPath(gameRoot).TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }

        public static string SourceUrl()
        {
            try
            {
                string f = Path.Combine(AppDir, "update_source.txt");
                if (File.Exists(f))
                {
                    string s = File.ReadAllText(f).Trim();
                    // plain http only to this PC (a local test server): the update it names is downloaded and run
                    if (s.StartsWith("https://") || s.StartsWith("http://127.0.0.1") || s.StartsWith("http://localhost")) return s;
                }
            }
            catch { }
            return "https://api.github.com/repos/" + Repo + "/releases/latest";
        }

        public class Info
        {
            public string Version;
            public string SetupUrl;
            public string PageUrl;
            public string Notes;
        }

        public static Info Latest(int timeoutMs, out string error)
        {
            error = null;
            try
            {
                ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072;
                var req = (HttpWebRequest)WebRequest.Create(SourceUrl());
                req.UserAgent = "SurrounSync-Updater";
                req.Accept = "application/vnd.github+json";
                req.Timeout = timeoutMs; req.ReadWriteTimeout = timeoutMs;
                string json;
                using (var resp = req.GetResponse())
                using (var r = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) json = r.ReadToEnd();
                var info = new Info();
                info.Version = Clean(Field(json, "tag_name"));
                info.PageUrl = Field(json, "html_url");
                info.Notes = Field(json, "body");
                var m = Regex.Match(json, "\"browser_download_url\"\\s*:\\s*\"([^\"]*" + Regex.Escape(SetupName) + ")\"");
                // (the setup it names is downloaded and run: from GitHub, only this repo's own release files)
                if (m.Success && SetupUrlOk(m.Groups[1].Value)) info.SetupUrl = m.Groups[1].Value;
                if (string.IsNullOrEmpty(info.Version)) { error = "no version in the release"; return null; }
                return info;
            }
            catch (WebException e)
            {
                var hr = e.Response as HttpWebResponse;
                error = hr != null && hr.StatusCode == HttpStatusCode.NotFound ? "no release published yet" : e.Message;
                return null;
            }
            catch (Exception e) { error = e.Message; return null; }
        }

        public static bool SetupUrlOk(string url)
        {
            if (url == null) return false;
            if (SourceUrl().StartsWith("https://api.github.com/"))
                return url.StartsWith("https://github.com/" + Repo + "/releases/download/", StringComparison.OrdinalIgnoreCase);
            // a source of its own in update_source.txt (a local test server): the same rule as for the source
            return url.StartsWith("https://") || url.StartsWith("http://127.0.0.1") || url.StartsWith("http://localhost");
        }

        static string Field(string json, string key)
        {
            var m = Regex.Match(json, "\"" + key + "\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
            if (!m.Success) return null;
            return Regex.Unescape(m.Groups[1].Value);
        }

        public static string Clean(string v)
        {
            if (v == null) return null;
            v = v.Trim();
            if (v.StartsWith("v") || v.StartsWith("V")) v = v.Substring(1);
            return v;
        }

        public static int Compare(string a, string b)
        {
            a = Clean(a) ?? ""; b = Clean(b) ?? "";
            string pa = "", pb = "";
            int i = a.IndexOf('-'); if (i >= 0) { pa = a.Substring(i + 1); a = a.Substring(0, i); }
            i = b.IndexOf('-'); if (i >= 0) { pb = b.Substring(i + 1); b = b.Substring(0, i); }
            var x = a.Split('.'); var y = b.Split('.');
            for (int k = 0; k < Math.Max(x.Length, y.Length); k++)
            {
                int u = 0, w = 0;
                if (k < x.Length) int.TryParse(x[k], out u);
                if (k < y.Length) int.TryParse(y[k], out w);
                if (u != w) return u < w ? -1 : 1;
            }
            if (pa == pb) return 0;
            if (pa == "") return 1;
            if (pb == "") return -1;
            return string.CompareOrdinal(pa, pb);
        }

        public static string ModVersion(string modDir) { return VersionField(modDir, "VERSION"); }
        public static string ModProtocol(string modDir) { return VersionField(modDir, "PROTOCOL"); }
        static string VersionField(string modDir, string key)
        {
            try
            {
                string f = Path.Combine(modDir, "Scripts", "mirror", "version.lua");
                if (!File.Exists(f)) return null;
                var m = Regex.Match(File.ReadAllText(f), key + "\\s*=\\s*\"?([0-9A-Za-z.\\-]+)\"?");
                return m.Success ? m.Groups[1].Value : null;
            }
            catch { return null; }
        }

    }

    // The mod's Lua reaches %LOCALAPPDATA%\SurrounDead through the old ANSI file API, which can't spell every
    // Windows user name (a Cyrillic name on English Windows comes out as "?"), and UE4SS hands Lua strings to UE
    // as UTF-8. When that path isn't plain ASCII, the setup and the bridge give it an ASCII name - its 8.3 short
    // path, else a junction under ProgramData - and write it to Win64\mirror_localdir.txt for the mod.
    public static class LocalAlias
    {
        public const string FileName = "mirror_localdir.txt";
        public static bool NoShortNames;   // (tests: a drive with 8.3 names switched off)

        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
        static extern uint GetShortPathName(string longPath, StringBuilder shortPath, uint size);

        public static bool Ascii(string s)
        {
            foreach (char c in s) if (c > 126 || c < 32) return false;
            return true;
        }

        public static string LocalDir()
        {
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SurrounDead");
        }

        static string Short(string path)
        {
            try
            {
                var sb = new StringBuilder(1024);
                uint n = GetShortPathName(path, sb, (uint)sb.Capacity);
                return n > 0 && n < sb.Capacity ? sb.ToString() : null;
            }
            catch { return null; }
        }

        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security,
            uint disposition, uint flags, IntPtr template);
        [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
        static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle dev, uint code, byte[] inBuf, int inSize,
            IntPtr outBuf, int outSize, out int returned, IntPtr overlapped);

        // An empty folder made a junction (a mount point) to target, the way mklink /J does - here, not by a hidden
        // cmd.exe: a program starting hidden shells is counted against it by antivirus (GitHub #3 / #7).
        static bool MakeJunction(string link, string target)
        {
            string full = Path.GetFullPath(target).TrimEnd('\\');
            byte[] sub = Encoding.Unicode.GetBytes(@"\??\" + full), print = Encoding.Unicode.GetBytes(full);
            int dataLen = 8 + sub.Length + 2 + print.Length + 2;
            var buf = new byte[8 + dataLen];
            Action<int, int> u16 = (at, v) => { buf[at] = (byte)v; buf[at + 1] = (byte)(v >> 8); };
            BitConverter.GetBytes(0xA0000003u).CopyTo(buf, 0);   // IO_REPARSE_TAG_MOUNT_POINT
            u16(4, dataLen);
            u16(8, 0); u16(10, sub.Length);                       // the substitute name, then its 0
            u16(12, sub.Length + 2); u16(14, print.Length);       // the name shown, then its 0
            sub.CopyTo(buf, 16);
            print.CopyTo(buf, 16 + sub.Length + 2);
            Directory.CreateDirectory(link);
            bool ok = false;
            // GENERIC_WRITE, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT
            using (var h = CreateFile(link, 0x40000000, 0, IntPtr.Zero, 3, 0x02000000 | 0x00200000, IntPtr.Zero))
            {
                int got;
                if (!h.IsInvalid) ok = DeviceIoControl(h, 0x000900A4 /* FSCTL_SET_REPARSE_POINT */, buf, buf.Length, IntPtr.Zero, 0, out got, IntPtr.Zero);
            }
            if (!ok)
            {
                try { Directory.Delete(link); }
                catch (IOException) { ok = false; /* not empty after all: left as it is, no alias made */ }
                catch (UnauthorizedAccessException) { ok = false; /* (same) */ }
            }
            return ok && Directory.Exists(link);
        }

        static string Junction(string target)
        {
            string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "SurrounSync", "links");
            uint h = 2166136261;
            foreach (char c in target.ToLowerInvariant()) { h ^= c; h *= 16777619; }
            string link = Path.Combine(root, "local-" + h.ToString("x8"));
            if (!Ascii(link)) return null;
            try
            {
                if (Directory.Exists(link) && File.Exists(Path.Combine(link, ".surrounsync_alias")) &&
                    File.ReadAllText(Path.Combine(link, ".surrounsync_alias")).Trim() == target) return link;
                Directory.CreateDirectory(root);
                if (Directory.Exists(link)) Directory.Delete(link);   // a stale junction (deletes the link only)
                if (!MakeJunction(link, target)) return null;
                File.WriteAllText(Path.Combine(link, ".surrounsync_alias"), target);   // (lands in the real folder)
                return link;
            }
            catch { return null; }
        }

        // Writes (or removes) the alias file in win64; returns the path the mod should use and how it was made.
        public static string Ensure(string win64, out string how) { return Ensure(win64, LocalDir(), out how); }
        public static string Ensure(string win64, string local, out string how)
        {
            string file = Path.Combine(win64, FileName);
            how = "plain";
            try { Directory.CreateDirectory(local); } catch { }
            if (Ascii(local))
            {
                try { if (File.Exists(file)) File.Delete(file); } catch { }
                return local;
            }
            string alias = NoShortNames ? null : Short(local);
            how = "short path";
            if (alias == null || !Ascii(alias) || !Directory.Exists(alias)) { alias = Junction(local); how = "junction"; }
            if (alias == null) { how = "none"; return null; }
            try { File.WriteAllText(file, alias + "\r\n", Encoding.ASCII); } catch { how = "can't write " + file; return null; }
            return alias;
        }
    }

    public static class Game
    {
        public const string AppId = "1645820";
        public const string Exe = "SurrounDead-Win64-Shipping.exe";
        // Engine the mod (and its UE4SS signatures and bundled pak) are made for.
        public const string Engine = "5.6";

        public static string EngineOf(string win64)
        {
            try
            {
                var v = FileVersionInfo.GetVersionInfo(Path.Combine(win64, Exe));
                return v.FileMajorPart + "." + v.FileMinorPart + "." + v.FileBuildPart;
            }
            catch { return null; }
        }

        public static bool EngineOk(string win64)
        {
            string e = EngineOf(win64);
            return e == null || e.StartsWith(Engine + ".");
        }

        public static string Win64(string game) { return Path.Combine(game, "SurrounDead", "Binaries", "Win64"); }

        // Two installs on one PC (the test kit) run two games of the same name: the one started from win64 is ours.
        public static bool RunsFrom(Process p, string win64)
        {
            try
            {
                string dir = Path.GetDirectoryName(p.MainModule.FileName);
                return string.Equals(Path.GetFullPath(dir).TrimEnd('\\'), Path.GetFullPath(win64).TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);
            }
            catch (Exception) { return false; }   // (no access to that process's modules)
        }

        // Our own game still runs: a process of that name started from win64. The kit's other install runs a game of the
        // same name (kit 2026-11-01: the host's game crashed, its bridge saw the guest's game and told the guest "alive"
        // for good). One whose path can't be read counts as ours, and a win64 without the game in it (another folder
        // layout) matches by name: a bridge that quits under its running game drops its player. One with no threads isn't
        // a game: Windows' crash copy of it (2026-11-03 17:10, PID 15408, no path, never ends) kept the radio helper up
        // from the game folder, and Steam wouldn't start the game again - here it would have kept the bridge up.
        public static bool RunningFrom(string process, string win64)
        {
            bool byName = win64 == null || !File.Exists(Path.Combine(win64, process + ".exe"));
            foreach (var p in Process.GetProcessesByName(process))
            {
                int threads;
                try { threads = p.Threads.Count; }
                catch (InvalidOperationException) { threads = 0; }   // ended between the list and the read
                if (threads == 0) continue;
                if (byName) return true;
                try
                {
                    string dir = Path.GetDirectoryName(p.MainModule.FileName);
                    if (string.Equals(Path.GetFullPath(dir).TrimEnd('\\'), Path.GetFullPath(win64).TrimEnd('\\'), StringComparison.OrdinalIgnoreCase)) return true;
                }
                catch (Exception) { return true; }
            }
            return false;
        }

        // The game process with a window: the one from win64 when there is one, else the first (win64 null = the first).
        public static Process Pick(string process, string win64)
        {
            Process first = null;
            foreach (var x in Process.GetProcessesByName(process))
            {
                if (x.MainWindowHandle == IntPtr.Zero) continue;
                if (win64 == null) return x;
                if (RunsFrom(x, win64)) return x;
                if (first == null) first = x;
            }
            return first;
        }
        public static bool IsGame(string game)
        {
            return !string.IsNullOrEmpty(game) && File.Exists(Path.Combine(Win64(game), Exe));
        }

        public static string Find()
        {
            var roots = new List<string>();
            foreach (var k in new[] { @"HKEY_CURRENT_USER\Software\Valve\Steam", @"HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Valve\Steam" })
            {
                foreach (var v in new[] { "SteamPath", "InstallPath" })
                {
                    try { var s = Registry.GetValue(k, v, null) as string; if (!string.IsNullOrEmpty(s)) roots.Add(s.Replace('/', '\\')); }
                    catch { }
                }
            }
            roots.Add(@"C:\Program Files (x86)\Steam");
            var libs = new List<string>();
            foreach (var r in roots)
            {
                if (!libs.Contains(r)) libs.Add(r);
                try
                {
                    string vdf = Path.Combine(r, "steamapps", "libraryfolders.vdf");
                    if (!File.Exists(vdf)) continue;
                    foreach (Match m in Regex.Matches(File.ReadAllText(vdf), "\"path\"\\s+\"([^\"]+)\""))
                    {
                        string p = m.Groups[1].Value.Replace("\\\\", "\\");
                        if (!libs.Contains(p)) libs.Add(p);
                    }
                }
                catch { }
            }
            foreach (var l in libs)
            {
                string g = Path.Combine(l, "steamapps", "common", "SurrounDead");
                if (IsGame(g)) return g;
            }
            return null;
        }

        public static string BuildId(string game)
        {
            try
            {
                string mf = Path.Combine(Path.GetDirectoryName(Path.GetDirectoryName(game)), "appmanifest_" + AppId + ".acf");
                var m = Regex.Match(File.ReadAllText(mf), "\"buildid\"\\s+\"(\\d+)\"");
                return m.Success ? m.Groups[1].Value : "?";
            }
            catch { return "?"; }
        }

        public static bool Running(string game)
        {
            string exe = Path.Combine(Win64(game), Exe);
            foreach (var p in Process.GetProcessesByName(Path.GetFileNameWithoutExtension(Exe)))
            {
                try { if (string.Equals(p.MainModule.FileName, exe, StringComparison.OrdinalIgnoreCase)) return true; }
                catch { return true; }
            }
            return false;
        }
    }

    public static class Dumps
    {
        [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
        class MemStatus
        {
            public uint Length = 64, Load;
            public ulong TotalPhys, AvailPhys, TotalPageFile, AvailPageFile, TotalVirtual, AvailVirtual, AvailExtended;
        }
        [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GlobalMemoryStatusEx([System.Runtime.InteropServices.In, System.Runtime.InteropServices.Out] MemStatus m);

        // RAM and commit (RAM + page file: what Windows can still hand out - a full one freezes or kills the game)
        public static string Memory()
        {
            var m = new MemStatus();
            if (!GlobalMemoryStatusEx(m)) return "memory ?";
            const double G = 1024.0 * 1024 * 1024;
            return string.Format("RAM {0:0.0}/{1:0.0} GB free, commit {2:0.0} of {3:0.0} GB used", m.AvailPhys / G, m.TotalPhys / G,
                (m.TotalPageFile - m.AvailPageFile) / G, m.TotalPageFile / G);
        }
    }

    // Beside the game for the whole session (the bridge starts it): a health line every 30 s, and when the game stops
    // responding, which threads burn CPU plus a stack dump (8 s and 30 s in) - a frozen game writes no crash report
    // of its own (a guest froze 7 times in one evening with nothing to show for it, 2026-10-27).
    public sealed class GameWatch
    {
        public static string HangDirOverride;   // tests
        public static string HangDir { get { return HangDirOverride ?? Path.Combine(Release.AppDir, "hangs"); } }
        const int MaxDumps = 6;
        // the mod writes it when a level load starts and removes it when the world is ready (session.lua WORLD_LOAD)
        public const string WorldLoadFile = "mirror_world_load.txt";
        public const string DuringLoad = "during a world load";
        const int WorldLoadMaxS = 180;
        // The mod starts the bridge while the game boots, so the watch's first look often finds the window not
        // answering: UE4SS, the mods' start-up and the main menu's load hold the game thread (a guest's 4 s at 10 s in,
        // report 2026-10-31 00:49, and 2 s in an earlier one). A stall that begins this early is the game starting.
        public const string WhileStarting = "while the game starts";
        public static int StartingS = 60;   // (tests set 0: their frozen process is seconds old)
        readonly Action<string> log;
        readonly string process, win64;
        string startPart = "";
        DateTime hungSince = DateTime.MinValue, lastHealth = DateTime.MinValue, cpuAt = DateTime.MinValue;
        TimeSpan cpu;
        int dumps, sessionDumps;

        public GameWatch(Action<string> log, string process = null, string win64 = null)
        {
            this.log = log;
            this.process = process ?? Path.GetFileNameWithoutExtension(Game.Exe);
            this.win64 = win64;
        }

        // " during a world load" while the mod's load marker is fresh (a join load blocks the game thread 10-30 s)
        string LoadPart()
        {
            if (win64 == null) return "";
            try
            {
                var f = new FileInfo(Path.Combine(win64, WorldLoadFile));
                return f.Exists && (DateTime.Now - f.LastWriteTime).TotalSeconds < WorldLoadMaxS ? " " + DuringLoad : "";
            }
            catch (IOException) { return ""; }
        }

        static string StartPart(Process p, DateTime now)
        {
            try { return (now - p.StartTime).TotalSeconds < StartingS ? " " + WhileStarting : ""; }
            catch (InvalidOperationException) { return ""; }
            catch (System.ComponentModel.Win32Exception) { return ""; }
        }

        string StepPart()
        {
            if (win64 == null) return "";
            string s = Diagnose.NewestStep(Report.ReadText(Path.Combine(win64, "mirror_steps.txt")));
            if (s == null) s = Report.ReadText(Path.Combine(win64, "mirror_step.txt"));   // a mod from before 1.0.1
            return string.IsNullOrWhiteSpace(s) || s.TrimStart().StartsWith("(") ? "" : " | mod step: " + s.Trim();
        }

        public void Start()
        {
            var th = new System.Threading.Thread(() =>
            {
                while (true) { try { Tick(); } catch (Exception e) { log("watch: " + e.Message); } System.Threading.Thread.Sleep(2000); }
            });
            th.IsBackground = true;
            th.Name = "game watch";
            th.Start();
        }

        void Tick()
        {
            Process p = Game.Pick(process, win64);
            if (p == null) { hungSince = DateTime.MinValue; return; }
            bool responding = p.Responding;   // (asks the game's window, waits up to 5 s)
            DateTime now = DateTime.Now;
            if (!responding)
            {
                if (hungSince == DateTime.MinValue)
                {
                    // (Responding waited up to 5 s: the stall began before this look)
                    hungSince = now; dumps = 0; startPart = StartPart(p, now.AddSeconds(-5));
                    log("watch: the game stopped responding" + startPart + LoadPart() + " - " + Dumps.Memory());
                }
                double s = (now - hungSince).TotalSeconds;
                if ((dumps == 0 && s >= 8) || (dumps == 1 && s >= 30)) Capture(p, s);
            }
            else if (hungSince != DateTime.MinValue)
            {
                log(string.Format("watch: the game responds again after {0:0} s{1}", (now - hungSince).TotalSeconds, startPart));
                hungSince = DateTime.MinValue;
            }
            if ((now - lastHealth).TotalSeconds >= 30) { lastHealth = now; log("watch: " + Health(p, now)); }
        }

        string Health(Process p, DateTime now)
        {
            string cpuPart = "";
            var c = p.TotalProcessorTime;
            if (cpuAt != DateTime.MinValue)
                cpuPart = string.Format(", CPU {0:0}%", 100.0 * (c - cpu).TotalSeconds / Math.Max(0.1, (now - cpuAt).TotalSeconds) / Environment.ProcessorCount);
            cpu = c; cpuAt = now;
            return string.Format("game {0} MB private, {1} MB in RAM, {2} threads, {3} handles{4} | {5}",
                p.PrivateMemorySize64 >> 20, p.WorkingSet64 >> 20, p.Threads.Count, p.HandleCount, cpuPart, Dumps.Memory());
        }

        // Which threads use CPU over one second: a spinning game thread (a loop) vs everything waiting (a deadlock or I/O).
        internal static string Busy(Process p)
        {
            var before = new Dictionary<int, TimeSpan>();
            // (a thread that ended meanwhile is skipped)
            foreach (ProcessThread t in p.Threads)
            {
                try { before[t.Id] = t.TotalProcessorTime; }
                catch (InvalidOperationException) { continue; }
                catch (System.ComponentModel.Win32Exception) { continue; }
            }
            System.Threading.Thread.Sleep(1000);
            p.Refresh();
            var used = new List<KeyValuePair<int, double>>();
            foreach (ProcessThread t in p.Threads)
            {
                TimeSpan b;
                try { if (before.TryGetValue(t.Id, out b)) used.Add(new KeyValuePair<int, double>(t.Id, (t.TotalProcessorTime - b).TotalMilliseconds)); }
                catch (InvalidOperationException) { continue; }
                catch (System.ComponentModel.Win32Exception) { continue; }
            }
            used.Sort((a, b2) => b2.Value.CompareTo(a.Value));
            var sb = new StringBuilder();
            double total = 0;
            foreach (var u in used) total += u.Value;
            sb.AppendFormat("{0} threads used {1:0} ms of CPU in 1 s; busiest:", used.Count, total);
            for (int i = 0; i < Math.Min(5, used.Count); i++) sb.AppendFormat(" #{0} {1:0} ms", used[i].Key, used[i].Value);
            return sb.ToString();
        }

        void Capture(Process p, double secs)
        {
            dumps++;
            string busy = "";
            try { busy = Busy(p); } catch (Exception e) { busy = "CPU sample failed: " + e.Message; }
            string note = string.Format("frozen {0:0} s{1} | {2} | {3} | {4}{5}", secs, startPart + LoadPart(), busy, Dumps.Memory(),
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"), StepPart());
            if (sessionDumps >= MaxDumps) { log("watch: still frozen (" + note + ") - no more notes this session"); return; }
            sessionDumps++;
            Directory.CreateDirectory(HangDir);
            string name = "hang-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + "-" + dumps;
            // (no dump of the game's memory any more: a program that dumps another process is how password stealers read
            // lsass, and antivirus counts the call itself against the connector - GitHub #3 / #7)
            log("watch: game frozen - note " + name + ".txt (" + note + ")");
            File.WriteAllText(Path.Combine(HangDir, name + ".txt"), note + "\r\n");
            // keep the newest few
            var old = new List<FileInfo>(new DirectoryInfo(HangDir).GetFiles("hang-*"));
            old.Sort((a, b) => b.LastWriteTime.CompareTo(a.LastWriteTime));
            for (int i = 2 * MaxDumps; i < old.Count; i++) { try { old[i].Delete(); } catch (IOException) { } }
        }
    }

    public static class Report
    {
        public static string Create(string win64, out string error) { return Create(win64, out error, false, null); }
        public static string Create(string win64, out string error, bool lite) { return Create(win64, out error, lite, null); }

        public static string OutDir;   // tests: where report zips go instead of the desktop
        public static string LocalDir; // tests: the game's %LOCALAPPDATA% folder (SurrounDead)
        public static bool NoSystem;   // tests: no dump of a running game, no game-watch freezes, no Windows records

        public static string Create(string win64, out string error, bool lite, string message) { return Create(win64, out error, lite, message, null); }

        // the file name a partner's log goes under in the zip: letters, digits, - _ and space only (no path in it)
        public static string SafeName(string s)
        {
            var sb = new StringBuilder();
            foreach (char c in s ?? "") sb.Append(char.IsLetterOrDigit(c) || c == '-' || c == '_' || c == ' ' ? c : '_');
            string r = sb.ToString().Trim();
            if (r.Length > 40) r = r.Substring(0, 40).Trim();
            return r.Trim('_', ' ').Length == 0 ? "player" : r;
        }

        // message = what the player typed into the bug report box (kept as message.txt in the zip and shown with the post)
        // partners = the other players' recent SurrounSync logs, fetched over the link for this report (their name, the
        // log's end; null: asked, no answer); null when nobody was asked
        public static string Create(string win64, out string error, bool lite, string message, IList<KeyValuePair<string, string>> partners)
        {
            error = null;
            try
            {
                if (win64 == null || !File.Exists(Path.Combine(win64, Game.Exe)))
                {
                    string g = Game.Find();
                    win64 = g != null ? Game.Win64(g) : null;
                }
                string desk = OutDir ?? Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                if (string.IsNullOrEmpty(desk) || !Directory.Exists(desk)) desk = Release.AppDir;
                Directory.CreateDirectory(desk);
                string zip = lite ? Path.Combine(Path.GetTempPath(), "SurrounSync-report-small.zip")
                    : Path.Combine(desk, "SurrounSync-report-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".zip");
                tail = lite ? 3 * 1024 * 1024 : 0;
                string local = LocalDir ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SurrounDead");
                using (var fs = new FileStream(zip, FileMode.Create))
                using (var z = new ZipArchive(fs, ZipArchiveMode.Create))
                {
                    message = string.IsNullOrEmpty(message) || message.Trim() == "" ? null : Diagnose.Scrub(message.Trim());
                    Add(z, "report.txt", Encoding.UTF8.GetBytes(Diagnose.Scrub(Summary(win64, local, message, partners))));
                    if (message != null)
                        Add(z, "message.txt", Encoding.UTF8.GetBytes(message));
                    // (each scrubbed by its own player's bridge before it was sent - their user name too - and again here)
                    if (partners != null)
                    {
                        var used = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                        foreach (var p in partners)
                        {
                            if (p.Value == null) continue;
                            string n = SafeName(p.Key), name = n;
                            for (int i = 2; !used.Add(name); i++) name = n + " " + i;
                            Add(z, "partner/" + name + "/mirror_log.txt", Encoding.UTF8.GetBytes(Diagnose.Scrub(p.Value)));
                        }
                    }
                    if (win64 != null)
                    {
                        foreach (var n in new[] { "mirror_log.txt", "mirror_log.1.txt", "mirror_log.2.txt", "mirror_settings.txt", "mirror_role.txt" })
                            if (!(lite && n == "mirror_log.2.txt")) AddFile(z, Path.Combine(win64, n), "game/" + n);
                        foreach (var n in Diagnose.StepFiles) AddFile(z, Path.Combine(win64, n), "game/" + n);
                        AddFile(z, Path.Combine(win64, "ue4ss", "UE4SS.log"), "game/UE4SS.log");
                        AddFile(z, Path.Combine(win64, "ue4ss", "Mods", "mods.txt"), "game/mods.txt");
                        AddFile(z, Path.Combine(win64, "ue4ss", "UE4SS-settings.ini"), "game/UE4SS-settings.ini");
                    }
                    try { foreach (var f in Directory.GetFiles(local, "mirror_bridge*.log")) AddFile(z, f, "connector/" + Path.GetFileName(f)); }
                    catch { }
                    AddFile(z, Path.Combine(local, "Saved", "Logs", "SurrounDead.log"), "game/SurrounDead.log");
                    // a restarted game renames the last run's log (the one that crashed) to SurrounDead-backup-<date>.log
                    try
                    {
                        string prev = null; DateTime at = DateTime.MinValue;
                        foreach (var f in Directory.GetFiles(Path.Combine(local, "Saved", "Logs"), "SurrounDead-backup-*.log"))
                        { var t = File.GetLastWriteTime(f); if (t > at) { at = t; prev = f; } }
                        if (prev != null && new FileInfo(prev).Length < 8 * 1024 * 1024) AddFile(z, prev, "game/SurrounDead-previous.log");
                    }
                    catch { }
                    string crash = NewestCrash(local);
                    if (crash != null)
                        foreach (var f in Directory.GetFiles(crash))
                        {
                            var fi = new FileInfo(f);
                            if (fi.Length < 8 * 1024 * 1024 && !(lite && fi.Extension.ToLowerInvariant() == ".dmp")) AddFile(z, f, "crash/" + fi.Name);
                        }
                    if (!NoSystem)
                    {
                        AddHangNote(z, win64);
                        AddWatchHangs(z, lite);
                        AddWindows(z);
                    }
                    if (win64 != null)
                        foreach (var n in Diagnose.StepRings)
                        {
                            string steps = RecentSteps(Path.Combine(win64, n));
                            if (steps != null) Add(z, "game/recent_" + n, Encoding.UTF8.GetBytes(Diagnose.Scrub(steps)));
                        }
                }
                return zip;
            }
            catch (Exception e) { error = e.Message; return null; }
        }

        public sealed class Triage { public string Level = "INFO"; public int Color = 0x43A047; public List<string> Reasons = new List<string>(); }

        static readonly string[] SaveAlarms = {
            "slotguard: refused", "couldn't copy the character home", "GHOST ActorPreSave", "GHOST ActorLoaded",
            "did NOT save", "unreadable session log", "session log - nothing was done", "was NOT copied over it",
        };
        static readonly string[] SaveNotes = { "session: firewall", "co-op character not applied" };

        public static Triage Classify(string win64)
        {
            var t = new Triage();
            int errors = 0, warns = 0, alarms = 0, notes = 0;
            string firstError = null, firstAlarm = null;
            if (win64 != null)
                foreach (var line in ReadLines(Path.Combine(win64, "mirror_log.txt")))
                {
                    if (line.Contains("[ERROR]") || line.Contains("safe() caught")) { errors++; if (firstError == null) firstError = line; }
                    else if (line.Contains("[WARN]")) warns++;
                    foreach (var a in SaveAlarms) if (line.Contains(a)) { alarms++; if (firstAlarm == null) firstAlarm = line; break; }
                    foreach (var n in SaveNotes) if (line.Contains(n)) { notes++; break; }
                }
            string local = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SurrounDead");
            string crash = NewestCrash(local);
            bool crashed = false;
            if (crash != null)
            {
                var when = Directory.GetLastWriteTime(crash);
                if ((DateTime.Now - when).TotalHours < 3)
                {
                    crashed = true;
                    string msg = "";
                    try
                    {
                        var m = Regex.Match(File.ReadAllText(Path.Combine(crash, "CrashContext.runtime-xml")), "<ErrorMessage>([^<]*)</ErrorMessage>");
                        if (m.Success) msg = ": " + m.Groups[1].Value.Trim();
                    }
                    catch { }
                    if (msg.Length > 220) msg = msg.Substring(0, 220) + "...";
                    t.Reasons.Add("Game crashed at " + when.ToString("HH:mm") + msg);
                }
            }
            if (alarms > 0) t.Reasons.Add("Save safety acted " + alarms + "x - first: " + Short(firstAlarm));
            if (notes > 0) t.Reasons.Add("Save protection redirected or kept something " + notes + "x (worked as designed - check why)");
            if (errors > 0) t.Reasons.Add(errors + " mod error(s) this run - first: " + Short(firstError));
            if (warns > 0) t.Reasons.Add(warns + " warning(s) this run");
            if (crashed || alarms > 0) { t.Level = "CRITICAL"; t.Color = 0xE53935; }
            else if (errors > 0) { t.Level = "ERROR"; t.Color = 0xFB8C00; }
            else if (warns > 0 || notes > 0) { t.Level = "MINOR"; t.Color = 0xFDD835; }
            else t.Reasons.Add("No errors or crashes in the logs - the player saw something the logs don't show");
            return t;
        }

        static string Short(string line)
        {
            if (line == null) return "";
            int i = line.IndexOf("] ", StringComparison.Ordinal);
            string s = (i >= 0 ? line.Substring(i + 2) : line).Trim();
            return s.Length > 200 ? s.Substring(0, 200) + "..." : s;
        }

        static string Reporter()
        {
            try
            {
                string f = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SurrounDead", "mirror_lobby.txt");
                foreach (var line in File.ReadAllLines(f))
                {
                    var m = Regex.Match(line, "^me (\\d+) \\S+ (.+)$");
                    if (m.Success) return m.Groups[2].Value.Trim() + " (" + m.Groups[1].Value + ")";
                }
            }
            catch { }
            return "";
        }

        static string NewestCrash(string local)
        {
            try
            {
                string dir = Path.Combine(local, "Saved", "Crashes");
                if (!Directory.Exists(dir)) return null;
                string best = null; DateTime t = DateTime.MinValue;
                foreach (var d in Directory.GetDirectories(dir))
                {
                    var w = Directory.GetLastWriteTime(d);
                    if (w > t) { t = w; best = d; }
                }
                return best;
            }
            catch { return null; }
        }

        static string Summary(string win64, string local, string message, IList<KeyValuePair<string, string>> partners)
        {
            var sb = new StringBuilder();
            sb.AppendLine("SurrounSync bug report - " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"));
            sb.AppendLine("Send this zip to the SurrounSync developer along with what you were doing when it went wrong.");
            sb.AppendLine();
            try { sb.Append(Diagnose.Text(Diagnose.Run(win64, local, partners), message)); }
            catch (Exception e) { sb.AppendLine("(diagnosis failed: " + e.Message + ")"); }
            sb.AppendLine();
            sb.AppendLine("==================== SYSTEM DETAILS ====================");
            var tri = Classify(win64);
            sb.AppendLine("Severity: " + tri.Level);
            foreach (var r in tri.Reasons) sb.AppendLine("  - " + r);
            string who = Reporter();
            if (who != "") sb.AppendLine("From: " + who);
            sb.AppendLine();
            string mod = win64 != null ? Path.Combine(win64, "ue4ss", "Mods", "SurrounSync") : null;
            sb.AppendLine("SurrounSync: " + (Release.ModVersion(mod) ?? "?") + " (protocol " + (Release.ModProtocol(mod) ?? "?") + ")");
            string game = win64 != null ? Path.GetFullPath(Path.Combine(win64, "..", "..", "..")) : null;
            sb.AppendLine("Game: " + (game ?? "?") + " (Steam build " + (game != null ? Game.BuildId(game) : "?") + ")");
            string ue4ss = win64 != null ? Path.Combine(win64, "ue4ss", "UE4SS.dll") : null;
            string uv = "missing";
            try { if (ue4ss != null && File.Exists(ue4ss)) uv = FileVersionInfo.GetVersionInfo(ue4ss).FileVersion ?? "present"; } catch { }
            sb.AppendLine("UE4SS: " + uv);
            if (win64 != null)
            {
                string eng = Game.EngineOf(win64);
                long size = 0;
                try { size = new FileInfo(Path.Combine(win64, Game.Exe)).Length; } catch { }
                sb.AppendLine("Game program: Unreal " + (eng ?? "?") + ", " + size + " bytes" + (Game.EngineOk(win64) ? "" :
                    "  <-- NOT the current game (needs Unreal " + Game.Engine + "): mismatched game files. Verify the game files in Steam."));
                string ul = ReadText(Path.Combine(win64, "ue4ss", "UE4SS.log"));
                if (ul != null && (ul.Contains("Fatal Error") || ul.Contains("AOB scans could not be completed")))
                    sb.AppendLine("UE4SS start: FAILED (" + (ul.Contains("Found EngineVersion: " + Game.Engine) ? "signature scan" : "game version not supported") +
                        ") - no mods ran in that game run");
                sb.AppendLine(@"Pak mods (Content\Paks\~mods, LogicMods):");
                int paks = 0;
                foreach (var sub in new[] { "~mods", "LogicMods" })
                    try
                    {
                        string d = Path.Combine(game, "SurrounDead", "Content", "Paks", sub);
                        if (!Directory.Exists(d)) continue;
                        foreach (var f in Directory.GetFiles(d, "*.pak", SearchOption.AllDirectories))
                        {
                            var fi = new FileInfo(f);
                            sb.AppendLine("  " + sub + "\\" + f.Substring(d.Length + 1) + " (" + fi.Length + " bytes, " + fi.LastWriteTime.ToString("yyyy-MM-dd") + ")");
                            paks++;
                        }
                    }
                    catch { }
                if (paks == 0) sb.AppendLine("  none");
            }
            sb.AppendLine("Windows: " + WindowsName() + " (" + (Environment.Is64BitOperatingSystem ? "64" : "32") + "-bit)");
            sb.AppendLine("Memory: " + MemoryText());
            sb.AppendLine("Steam running: " + (Process.GetProcessesByName("steam").Length > 0 ? "yes" : "no"));
            sb.AppendLine("Game running: " + (Process.GetProcessesByName("SurrounDead-Win64-Shipping").Length > 0 ? "yes" : "no"));
            sb.AppendLine();
            if (win64 != null)
            {
                sb.AppendLine("Enabled UE4SS mods:");
                try
                {
                    foreach (var line in File.ReadAllLines(Path.Combine(win64, "ue4ss", "Mods", "mods.txt")))
                    {
                        var m = Regex.Match(line, "^\\s*([^;:#]+?)\\s*:\\s*1\\s*$");
                        if (m.Success) sb.AppendLine("  " + m.Groups[1].Value);
                    }
                }
                catch { sb.AppendLine("  (mods.txt not readable)"); }
                sb.AppendLine();
                sb.AppendLine("Problems in the last game run (mirror_log.txt):");
                int errors = 0, warns = 0;
                var last = new List<string>();
                foreach (var line in ReadLines(Path.Combine(win64, "mirror_log.txt")))
                {
                    bool e = line.Contains("[ERROR]") || line.Contains("safe() caught");
                    bool w = line.Contains("[WARN]");
                    if (e) errors++; else if (w) warns++;
                    if (e || w) { last.Add(line); if (last.Count > 40) last.RemoveAt(0); }
                }
                sb.AppendLine("  " + errors + " error(s), " + warns + " warning(s)" + (last.Count > 0 ? " - the last " + last.Count + ":" : ""));
                foreach (var l in last) sb.AppendLine("  " + l);
            }
            sb.AppendLine();
            string crash = NewestCrash(local);
            if (crash != null)
            {
                sb.AppendLine("Newest game crash: " + Directory.GetLastWriteTime(crash).ToString("yyyy-MM-dd HH:mm") + " (" + Path.GetFileName(crash) + ")");
                try
                {
                    var ctx = Path.Combine(crash, "CrashContext.runtime-xml");
                    string xml = File.ReadAllText(ctx);
                    var m = Regex.Match(xml, "<ErrorMessage>([^<]*)</ErrorMessage>");
                    if (m.Success) sb.AppendLine("  " + m.Groups[1].Value.Trim());
                    var en = Regex.Match(xml, "<EngineVersion>([^<]*)</EngineVersion>");
                    if (en.Success) sb.AppendLine("  engine at crash: " + en.Groups[1].Value.Trim());
                    var cs = Regex.Match(xml, @"<CallStack>([^<\s]*)");
                    if (cs.Success) sb.AppendLine("  crashed in: " + cs.Groups[1].Value.Trim() +
                        (cs.Groups[1].Value.StartsWith("UE4SS") ? " (a script mod's call - SurrounSync or another UE4SS mod)" : " (the game itself)"));
                }
                catch { }
                try
                {
                    // the mod step running when the run that ended at the crash stopped
                    string stepFile, step = Diagnose.StepAt(win64, Directory.GetLastWriteTime(crash), out stepFile);
                    if (step != null) sb.AppendLine("  SurrounSync step at the crash: " + step + " (" + stepFile + ")");
                }
                catch { }
            }
            else sb.AppendLine("No game crash reports.");
            return sb.ToString();
        }

        static string WindowsName()
        {
            const string K = @"HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion";
            try
            {
                string name = (Registry.GetValue(K, "ProductName", "Windows") as string) ?? "Windows";
                string build = (Registry.GetValue(K, "CurrentBuild", "") as string) ?? "";
                string disp = (Registry.GetValue(K, "DisplayVersion", "") as string) ?? "";
                int b;
                if (int.TryParse(build, out b) && b >= 22000) name = name.Replace("Windows 10", "Windows 11");
                return name + (disp != "" ? " " + disp : "") + (build != "" ? ", build " + build : "");
            }
            catch { return "Windows"; }
        }

        static string MemoryText()
        {
            try
            {
                var pc = new Microsoft.VisualBasic.Devices.ComputerInfo();
                return (pc.TotalPhysicalMemory >> 30) + " GB RAM, " + (pc.AvailablePhysicalMemory >> 30) + " GB free";
            }
            catch { return "?"; }
        }

        static byte[] ReadShared(string path)
        {
            using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            using (var m = new MemoryStream()) { f.CopyTo(m); return m.ToArray(); }
        }

        internal static string ReadText(string path)
        {
            try { var d = File.Exists(path) ? ReadShared(path) : null; return d == null ? null : Encoding.UTF8.GetString(d); }
            catch { return null; }
        }

        static IEnumerable<string> ReadLines(string path)
        {
            byte[] b = null;
            try { if (File.Exists(path)) b = ReadShared(path); } catch { }
            if (b == null) yield break;
            using (var r = new StringReader(Encoding.UTF8.GetString(b)))
            {
                string line;
                while ((line = r.ReadLine()) != null) yield return line;
            }
        }

        [ThreadStatic] static int tail;
        static void AddFile(ZipArchive z, string path, string name)
        {
            try
            {
                if (!File.Exists(path)) return;
                byte[] d = ReadShared(path);
                if (tail > 0 && d.Length > tail) { var t = new byte[tail]; Array.Copy(d, d.Length - tail, t, 0, tail); d = t; }
                // text files are scrubbed of credentials, tokens and the Windows user name on the way into the zip
                string ext = Path.GetExtension(path).ToLowerInvariant();
                if (ext == ".txt" || ext == ".log" || ext == ".ini" || ext == ".xml" || ext == ".runtime-xml")
                    d = Encoding.UTF8.GetBytes(Diagnose.Scrub(Encoding.UTF8.GetString(d)));
                Add(z, name, d);
            }
            catch { }
        }

        public const long MaxStore = 90L * 1024 * 1024;   // the Realm server's report store (realms-backend MAX_REPORT)

        // A report goes to the Realm server: it keeps the zip (the mod's makers read every one, tools/reports.py) and posts
        // its summary to the makers' Discord with its own webhook. Until 1.1.4 the connector posted to that webhook
        // itself, its address in every copy: a program holding a Discord webhook that uploads a zip of the PC's files is
        // what password stealers look like, and Defender flagged the mod (GitHub #3 / #7). A build without a report
        // address (ReportTarget.Store, tools/report-target.ps1) sends only where SURROUNSYNC_TEST_REPORT_STORE says (a
        // local server), so tests never reach the real one; null: not sent.
        public static bool CanSend { get { return StoreUrl() != null; } }
        static string StoreUrl()
        {
            string t = Environment.GetEnvironmentVariable("SURROUNSYNC_TEST_REPORT_STORE") ?? "";
            if (t.StartsWith("http://127.0.0.1:")) return t.TrimEnd('/');
            return ReportTarget.Store.StartsWith("https://") ? ReportTarget.Store.TrimEnd('/') : null;
        }

        // the stored report's name, or null (error says why)
        public static string Store(string file, string level, out string error) { string post; return Store(file, level, out error, out post); }
        // post: the token the server gave for this report's Discord post (null: none)
        public static string Store(string file, string level, out string error, out string post)
        {
            error = post = null;
            string url = StoreUrl();
            if (url == null) { error = "no report store"; return null; }
            try
            {
                long len = new FileInfo(file).Length;
                if (len > MaxStore) { error = "over " + MaxStore / (1024 * 1024) + " MB"; return null; }
                ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072;
                var req = Reach.Create(url + "/v1/reports");
                req.Method = "POST";
                req.ContentType = "application/zip";
                req.ContentLength = len;
                req.AllowWriteStreamBuffering = false;   // (streamed from the file: up to 90 MB never sits in memory)
                req.Timeout = req.ReadWriteTimeout = 600000;
                req.UserAgent = "SurrounSync";
                req.Headers["X-Report-Level"] = Diagnose.Rank(level) > 0 ? level : "INFO";
                using (var fs = File.OpenRead(file))
                using (var rs = req.GetRequestStream()) fs.CopyTo(rs, 81920);
                using (var resp = (HttpWebResponse)req.GetResponse())
                using (var rd = new StreamReader(resp.GetResponseStream()))
                {
                    string answer = rd.ReadToEnd();
                    var m = Regex.Match(answer, "\"name\"\\s*:\\s*\"(\\d{10}-[A-Z]{4,8}-[0-9A-Z]{8}\\.zip)\"");
                    if (!m.Success) { error = "the report store sent no name"; return null; }
                    var p = Regex.Match(answer, "\"post\"\\s*:\\s*\"([A-Za-z0-9_-]{16,64})\"");
                    if (p.Success) post = p.Groups[1].Value;
                    return m.Groups[1].Value;
                }
            }
            catch (WebException we)
            {
                var r = we.Response as HttpWebResponse;
                error = r != null ? "the report store answered " + (int)r.StatusCode : we.Message;
                // (left open it holds one of the two connections .NET allows to that server, the Realm calls' too)
                if (r != null) r.Close(); else Reach.Forget(url);
                return null;
            }
            catch (Exception e) { error = e.Message; return null; }
        }

        // The stored report's Discord post, made by the server (see CanSend): the summary made here, scrubbed. true: posted
        // (false with error null: the server has no webhook set)
        public static bool PostSummary(string name, string post, string title, string text, string who, out string error)
        {
            error = null;
            string url = StoreUrl();
            if (url == null) { error = "no report store"; return false; }
            try
            {
                ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072;
                var data = Encoding.UTF8.GetBytes("{\"post\":" + JsonString(post) + ",\"title\":" + JsonString(title)
                    + ",\"text\":" + JsonString(text) + ",\"who\":" + JsonString(who) + "}");
                var req = Reach.Create(url + "/v1/reports/" + name + "/post");
                req.Method = "POST";
                req.ContentType = "application/json";
                req.ContentLength = data.Length;
                req.Timeout = req.ReadWriteTimeout = 120000;
                req.UserAgent = "SurrounSync";
                using (var rs = req.GetRequestStream()) rs.Write(data, 0, data.Length);
                using (var resp = (HttpWebResponse)req.GetResponse())
                using (var rd = new StreamReader(resp.GetResponseStream()))
                    return Regex.IsMatch(rd.ReadToEnd(), "\"posted\"\\s*:\\s*true");
            }
            catch (WebException we)
            {
                var r = we.Response as HttpWebResponse;
                error = r != null ? "the report server answered " + (int)r.StatusCode : we.Message;
                if (r != null) r.Close(); else Reach.Forget(url);
                return false;
            }
            catch (Exception e) { error = e.Message; return false; }
        }

        public static bool Send(string zip, string win64, out string error) { return Send(zip, win64, out error, null); }

        // partners: as for Create (the smaller copy made when the zip is too big carries them too)
        public static bool Send(string zip, string win64, out string error, IList<KeyValuePair<string, string>> partners)
        {
            error = null;
            if (!CanSend) { error = "this build has no report address"; return false; }
            string file = zip;
            try
            {
                string message = "";
                try
                {
                    using (var a = ZipFile.OpenRead(zip))
                    {
                        var e = a.GetEntry("message.txt");
                        if (e != null) using (var r = new StreamReader(e.Open())) message = r.ReadToEnd().Trim();
                    }
                }
                catch { }
                // the whole zip when the store takes it, else a smaller copy
                if (new FileInfo(zip).Length > MaxStore)
                {
                    string e2;
                    file = Create(win64, out e2, true, message, partners);
                    if (file == null) { error = "couldn't make a smaller copy: " + e2; return false; }
                    if (new FileInfo(file).Length > MaxStore) { error = "the report is too big to send"; return false; }
                }
                string local = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SurrounDead");
                var dg = Diagnose.Run(win64, local);
                var tri = Classify(win64);
                string level = Diagnose.Rank(tri.Level) > Diagnose.Rank(dg.Level) ? tri.Level : dg.Level;
                if (Duplicate(dg.Fingerprint, message, out error)) return false;
                string post, storeErr;
                string stored = Store(file, level, out storeErr, out post);
                if (stored == null) { error = storeErr; return false; }
                // (stored = the makers have it; the Discord post is the heads-up, a failed one is said but not a failure)
                Remember(dg.Fingerprint);
                string icon = level == "CRITICAL" ? "🔴" : level == "ERROR" ? "🟠" : level == "MINOR" ? "🟡" : "🟢";
                string desc = Diagnose.Scrub(Post(dg, message)), perr = "the server gave no post token";
                if (post == null || !PostSummary(stored, post, Trunc(icon + " " + dg.Top.Title, 250), Trunc(desc, 4000), Reporter(), out perr))
                    error = perr != null ? "stored as " + stored + ", but its Discord post failed: " + perr : null;
                return true;
            }
            catch (WebException we)
            {
                var r = we.Response as HttpWebResponse;
                error = r != null ? "the report server answered " + (int)r.StatusCode : we.Message;
                return false;
            }
            catch (Exception e) { error = e.Message; return false; }
            finally { if (file != zip) try { File.Delete(file); } catch { } }
        }

        static string Trunc(string s, int n) { return s.Length > n ? s.Substring(0, n - 3) + "..." : s; }

        // The Discord post: the player summary, the findings with how sure each is, then the versions.
        public static string Post(Diagnosis d, string message)
        {
            var t = d.Top;
            var sb = new StringBuilder();
            if (!string.IsNullOrEmpty(message)) sb.Append("**Message:** ").Append(Trunc(message.Replace('`', '\''), 1200)).Append("\n\n");
            sb.Append("**What happened:** ").Append(t.What).Append('\n');
            if (t.Affects != "") sb.Append("**Affects:** ").Append(t.Affects).Append('\n');
            if (t.Cause != "") sb.Append("**Why (").Append(t.Confidence).Append("):** ").Append(Trunc(t.Cause, 500)).Append('\n');
            if (t.PlayerTry != "") sb.Append("**Player can try:** ").Append(t.PlayerTry).Append('\n');
            if (t.DevLook != "") sb.Append("**Look at:** ").Append(Trunc(t.DevLook, 300)).Append('\n');
            foreach (var e in t.Evidence) sb.Append("> ").Append(Trunc(e.Replace('`', '\''), 300)).Append('\n');
            if (d.Findings.Count > 1)
            {
                sb.Append("\n**Also found:**\n");
                for (int i = 1; i < d.Findings.Count && i < 8; i++)
                {
                    var f = d.Findings[i];
                    sb.Append("• [").Append(f.Severity).Append(", ").Append(f.Confidence).Append("] ").Append(f.Title)
                      .Append(f.Count > 1 ? " (" + f.Count + "x)" : "").Append('\n');
                }
            }
            sb.Append('\n');
            foreach (var c in d.Context) if (!c.StartsWith("Last sync status")) sb.Append(Trunc(c, 300)).Append('\n');
            return sb.ToString();
        }

        // The same problem sent again within 15 minutes with nothing new from the player isn't sent twice.
        static string LastFile() { return Path.Combine(Release.AppDir, "last_report.txt"); }
        public static bool Duplicate(string fingerprint, string message, out string error)
        {
            error = null;
            if (!string.IsNullOrEmpty(message)) return false;
            try
            {
                var parts = File.ReadAllText(LastFile()).Split('\n');
                long ticks;
                if (parts.Length >= 2 && parts[1].Trim() == fingerprint && long.TryParse(parts[0].Trim(), out ticks))
                {
                    double min = (DateTime.UtcNow - new DateTime(ticks, DateTimeKind.Utc)).TotalMinutes;
                    if (min >= 0 && min < 15)
                    {
                        error = "the same report was already sent " + (int)min + " min ago - add a message to send it again";
                        return true;
                    }
                }
            }
            catch { }
            return false;
        }
        public static void Remember(string fingerprint)
        {
            try { Directory.CreateDirectory(Release.AppDir); File.WriteAllText(LastFile(), DateTime.UtcNow.Ticks + "\n" + fingerprint); } catch { }
        }

        static string JsonString(string s)
        {
            var sb = new StringBuilder("\"");
            foreach (char c in s)
            {
                if (c == '"' || c == '\\') sb.Append('\\').Append(c);
                else if (c == '\n') sb.Append("\\n");
                else if (c == '\r') { }
                else if (c < ' ') sb.Append(' ');
                else sb.Append(c);
            }
            return sb.Append('"').ToString();
        }

        // A frozen game leaves no crash report (a guest froze 7 times in saves and fights, 2026-10-27): a report made
        // while it hangs says so, with what its threads use. (It took a dump of the game's memory until 1.1.4: antivirus
        // counts a program dumping another one against it - that is how password stealers read lsass.)
        public static string HangProcess = Path.GetFileNameWithoutExtension(Game.Exe);   // tests: a frozen stand-in
        static void AddHangNote(ZipArchive z, string win64)
        {
            var procs = new List<Process>(Process.GetProcessesByName(HangProcess));
            // two installs on one PC: only this install's game (when it can be told apart)
            var ours = procs.FindAll(p => Game.RunsFrom(p, win64));
            foreach (var p in ours.Count > 0 ? ours : procs)
            {
                string note;
                try
                {
                    if (p.Responding) continue;   // (asks the game's window, waits up to 5 s)
                    string busy;
                    try { busy = GameWatch.Busy(p); } catch (Exception e) { busy = "CPU sample failed: " + e.Message; }
                    note = "The game was not responding when this report was made. " + busy + " | " + Dumps.Memory();
                }
                catch (Exception e) { note = "The game was not responding when this report was made (" + e.Message + ")"; }
                Add(z, "hang/hang.txt", Encoding.UTF8.GetBytes(note + "\r\n"));
            }
        }

        // The freezes the game watch caught (bridge, GameWatch) in the last 6 h: notes always, the newest dumps as they fit.
        static void AddWatchHangs(ZipArchive z, bool lite)
        {
            if (!Directory.Exists(GameWatch.HangDir)) return;
            var files = new List<FileInfo>(new DirectoryInfo(GameWatch.HangDir).GetFiles("hang-*"));
            files.Sort((a, b) => b.LastWriteTime.CompareTo(a.LastWriteTime));
            long room = lite ? 4L * 1024 * 1024 : 48L * 1024 * 1024;
            foreach (var f in files)
            {
                if ((DateTime.Now - f.LastWriteTime).TotalHours > 6) continue;
                bool dump = f.Extension.ToLowerInvariant() == ".dmp";
                if (dump && f.Length > room) continue;
                if (dump) { room -= f.Length; Add(z, "hang/" + f.Name, ReadShared(f.FullName)); }
                else AddFile(z, f.FullName, "hang/" + f.Name);
            }
        }

        // Windows' own record: crashes (1000), hangs (1002) and error reports (1001) of the game in the last 2 days,
        // plus memory - a freeze or kill that left nothing in the game's files still shows here.
        static void AddWindows(ZipArchive z)
        {
            var sb = new StringBuilder();
            sb.AppendLine(Dumps.Memory());
            try
            {
                // the game's name in the query itself: the newest 60 of ALL programs were often other apps only (audit N48).
                // Read here, not by a hidden wevtutil.exe: a program starting hidden system tools is counted against it by
                // antivirus (players' Defender flagged the mod, GitHub #3 / #7)
                string q = "*[System[(EventID=1000 or EventID=1001 or EventID=1002) and TimeCreated[timediff(@SystemTime) <= 172800000]]"
                    + " and EventData[Data='" + Game.Exe + "']]";
                var read = System.Threading.Tasks.Task.Run(() =>
                {
                    var t = new StringBuilder();
                    int n = 0;
                    var query = new System.Diagnostics.Eventing.Reader.EventLogQuery("Application",
                        System.Diagnostics.Eventing.Reader.PathType.LogName, q) { ReverseDirection = true };
                    using (var r = new System.Diagnostics.Eventing.Reader.EventLogReader(query))
                        for (var ev = r.ReadEvent(); ev != null && n < 60; ev = r.ReadEvent())
                            using (ev)
                            {
                                string desc = null;
                                try { desc = ev.FormatDescription(); }
                                catch (System.Diagnostics.Eventing.Reader.EventLogException) { desc = null; /* no message text for it: its raw values below */ }
                                if (desc == null)
                                {
                                    var parts = new List<string>();
                                    foreach (var p in ev.Properties) parts.Add(Convert.ToString(p.Value));
                                    desc = string.Join(" | ", parts);
                                }
                                if (desc.IndexOf("SurrounDead", StringComparison.OrdinalIgnoreCase) < 0) continue;
                                t.AppendFormat("Event[{0}] {1:yyyy-MM-dd HH:mm:ss} id {2} {3}\r\n{4}\r\n", n++, ev.TimeCreated, ev.Id,
                                    ev.ProviderName, desc.TrimEnd());
                            }
                    if (n == 0) t.AppendLine("No crash, hang or error report of the game in Windows' log (last 2 days).");
                    return t.ToString();
                });
                if (!read.Wait(10000)) throw new TimeoutException("the event log took over 10 s");
                sb.Append(read.Result);
            }
            catch (Exception e)
            {
                var inner = e is AggregateException && e.InnerException != null ? e.InnerException : e;
                sb.AppendLine("Windows event log not read: " + inner.Message);
            }
            Add(z, "windows/events.txt", Encoding.UTF8.GetBytes(Diagnose.Scrub(sb.ToString())));
        }

        // mirror_steps.txt is a ring of the mod's last 64 steps ("<seq> <time> <clock> <step>", crumb.lua): oldest first.
        public static string RecentSteps(string path)
        {
            string text = ReadText(path);
            if (text == null) return null;
            var rows = new List<KeyValuePair<long, string>>();
            foreach (var line in text.Split('\n'))
            {
                var m = Regex.Match(line, @"^(\d+) (.*\S)");
                long seq;
                if (m.Success && long.TryParse(m.Groups[1].Value, out seq)) rows.Add(new KeyValuePair<long, string>(seq, m.Groups[2].Value));
            }
            if (rows.Count == 0) return null;
            rows.Sort((a, b) => a.Key.CompareTo(b.Key));
            var sb = new StringBuilder("The mod's last " + rows.Count + " steps, oldest first (time, seconds since the game started, step):\r\n");
            foreach (var r in rows) sb.Append(r.Value).Append("\r\n");
            return sb.ToString();
        }

        static void Add(ZipArchive z, string name, byte[] data)
        {
            var e = z.CreateEntry(name, CompressionLevel.Optimal);
            using (var s = e.Open()) s.Write(data, 0, data.Length);
        }
    }
}
