// The files the game and this bridge pass to each other, without opening files: mirror_mem.bin, one small file kept in
// memory here and opened once by the game. The layout and the rules are described in the other half,
// mod/SurrounSync/Scripts/mirror/link_mem.lua. An older mod never opens it, and then nothing here changes anything.

using System;
using System.Collections.Generic;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Security.Cryptography;
using System.Text;

sealed class MemLink
{
    public const string FILE = "mirror_mem.bin";
    const long MAGIC = 0x31304D454D535353;
    const int HEAD = 56, BRIDGE_AT = 0, GAME_AT = 128, DATA_AT = 4096, RING = 1048576, PIECE = 65536;
    const int FIRST = 1, LAST = 2, GONE = 4, CMD = 8;
    const long BEAT_MS = 100;
    const long SILENT_MS = 15000;       // the game's beat stands still (a load, a crash, or it went back to files)
    const int MAX_TEXT = 16 * 1024 * 1024;

    readonly object gate = new object();
    readonly Action<string> log;
    FileStream file;
    MemoryMappedFile map;
    MemoryMappedViewAccessor view;

    long session, game;                 // mine, and the game's as last seen (0: none)
    bool connected;
    long wpos, rpos, gameRead, beat, beatAt = -BEAT_MS, gameBeat, gameBeatAt = -SILENT_MS;
    bool tell;
    readonly byte[] head = new byte[HEAD];

    // what the game reads, by file name: kept whole, a game that (re)connects gets all of it
    readonly Dictionary<string, string> toGame = new Dictionary<string, string>();
    readonly Dictionary<string, byte[]> pend = new Dictionary<string, byte[]>();    // waiting for room, null = removed
    readonly Queue<string> order = new Queue<string>();
    string cur; int curAt;              // the text being sent in pieces, and how far it got
    // what the game wrote, by file name (only the main loop touches these)
    readonly Dictionary<string, string> fromGame = new Dictionary<string, string>();
    readonly Dictionary<string, MemoryStream> parts = new Dictionary<string, MemoryStream>();
    readonly Queue<string> cmds = new Queue<string>();

    public DateTime BeatUtc = DateTime.MinValue;    // the connected game's last sign of life in here
    public int Times;
    public long Got, Sent, Full;

    public MemLink(Action<string> log) { this.log = log; }

    static long NewId()
    {
        var b = new byte[8];
        using (var r = RandomNumberGenerator.Create()) r.GetBytes(b);
        return (BitConverter.ToInt64(b, 0) & 0x3FFFFFFFFFFFFFFF) | 1;
    }

    // Only for the bridge that owns the folder. false: it can't be made here, everything goes by files.
    public bool Open(string dir)
    {
        try
        {
            string path = Path.Combine(dir, FILE);
            // (a game still running has it open: the same file is used again, never replaced)
            file = new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.ReadWrite);
            if (file.Length < DATA_AT + 2L * RING) file.SetLength(DATA_AT + 2L * RING);
            try { File.SetAttributes(path, FileAttributes.Temporary | FileAttributes.NotContentIndexed); }
            catch (Exception e) { log("memory link: couldn't mark the file as temporary (" + e.Message + ")"); }
            map = MemoryMappedFile.CreateFromFile(file, null, 0, MemoryMappedFileAccess.ReadWrite, null, HandleInheritability.None, true);
            view = map.CreateViewAccessor(0, DATA_AT + 2L * RING, MemoryMappedFileAccess.ReadWrite);
            session = NewId();
            WriteHead();
            return true;
        }
        catch (Exception e)
        {
            log("memory link: not available (" + e.Message + ") - using files");
            Close();
            return false;
        }
    }

    public void Close()
    {
        lock (gate)
        {
            try
            {
                if (view != null) { session = 0; WriteHead(); }     // (the game reads: stopped)
            }
            catch (Exception e) { log("memory link: closing: " + e.Message); }
            foreach (var d in new IDisposable[] { view, map, file })
                try { if (d != null) d.Dispose(); } catch (IOException e) { log("memory link: closing: " + e.Message); }
            view = null; map = null; file = null; connected = false;
        }
    }

    static long Check(long a, long b, long c, long d, long e)
    {
        unchecked
        {
            long k = 0x2545F4914F6CDD1D;
            k = (k ^ a) * 0x100000001B3; k = (k ^ b) * 0x100000001B3; k = (k ^ c) * 0x100000001B3;
            k = (k ^ d) * 0x100000001B3; return (k ^ e) * 0x100000001B3;
        }
    }

    void WriteHead()
    {
        beat++;
        var b = new byte[HEAD];
        long[] f = { MAGIC, session, wpos, game, rpos, beat, Check(session, wpos, game, rpos, beat) };
        Buffer.BlockCopy(f, 0, b, 0, HEAD);
        view.WriteArray(BRIDGE_AT, b, 0, HEAD);
        tell = false;
    }

    // connected, and the game showed itself in here lately
    public bool Active(long now) { return connected && now - gameBeatAt < SILENT_MS; }
    public bool Connected { get { return connected; } }

    // One round: the game's header, its new records, what waits for it. true: the game just connected (its command
    // file, if it left one, comes before anything it says in here).
    public bool Pump(long now)
    {
        lock (gate)
        {
            if (view == null) return false;
            bool fresh = false;
            view.ReadArray(GAME_AT, head, 0, HEAD);
            long magic = BitConverter.ToInt64(head, 0), ses = BitConverter.ToInt64(head, 8), written = BitConverter.ToInt64(head, 16),
                 ack = BitConverter.ToInt64(head, 24), read = BitConverter.ToInt64(head, 32), bt = BitConverter.ToInt64(head, 40);
            // (half written: the next round has it)
            if (magic == MAGIC && BitConverter.ToInt64(head, 48) == Check(ses, written, ack, read, bt))
            {
                if (ses != game) { Reset(); game = ses; tell = true; }
                if (game != 0 && ack == session)
                {
                    if (bt != gameBeat || !connected) { gameBeat = bt; gameBeatAt = now; BeatUtc = DateTime.UtcNow; }
                    if (!connected)
                    {
                        connected = fresh = true;
                        Times++;
                        fromGame.Clear();
                        foreach (var kv in toGame) Send(kv.Key, kv.Value);
                    }
                    else
                    {
                        gameRead = read;
                        if (!Take(written))
                        {
                            log("memory link: couldn't read what the game wrote - starting over");
                            Reset(); game = 0; session = NewId(); tell = true;
                        }
                    }
                }
            }
            if (connected) Flush();
            if (tell || now - beatAt >= BEAT_MS) { beatAt = now; WriteHead(); }
            return fresh;
        }
    }

    void Reset()
    {
        connected = false;
        wpos = rpos = gameRead = 0;
        pend.Clear(); order.Clear(); cur = null; parts.Clear();
    }

    // A file for the game. It is kept, and sent when the game is connected in here.
    public void Publish(string name, string text)
    {
        lock (gate)
        {
            if (view == null) return;
            toGame[name] = text;
            if (connected) Send(name, text);
        }
    }

    public void Remove(Func<string, bool> which)
    {
        lock (gate)
            foreach (var n in new List<string>(toGame.Keys))
                if (which(n)) { toGame.Remove(n); if (connected) Send(n, null); }
    }

    public List<KeyValuePair<string, string>> Published()
    {
        lock (gate) return new List<KeyValuePair<string, string>>(toGame);
    }

    void Send(string name, string text)
    {
        if (!pend.ContainsKey(name)) order.Enqueue(name);
        pend[name] = text == null ? null : Encoding.UTF8.GetBytes(text);
        if (cur == name) cur = null;    // (half sent: from the start again, the other side drops its pieces)
    }

    void Flush()
    {
        while (order.Count > 0)
        {
            string name = order.Peek();
            byte[] text = pend[name], nb = Encoding.UTF8.GetBytes(name);
            if (cur != name) { cur = name; curAt = 0; }
            int n = text == null ? 0 : Math.Min(PIECE, text.Length - curAt);
            int flags = text == null ? FIRST | LAST | GONE : (curAt == 0 ? FIRST : 0) | (curAt + n >= text.Length ? LAST : 0);
            int rest = 1 + 2 + nb.Length + n;
            if (4 + rest > RING - (wpos - gameRead)) { Full++; return; }
            var rec = new byte[4 + rest];
            Buffer.BlockCopy(BitConverter.GetBytes(rest), 0, rec, 0, 4);
            rec[4] = (byte)flags;
            rec[5] = (byte)nb.Length; rec[6] = (byte)(nb.Length >> 8);
            Buffer.BlockCopy(nb, 0, rec, 7, nb.Length);
            if (n > 0) Buffer.BlockCopy(text, curAt, rec, 7 + nb.Length, n);
            int at = (int)(wpos % RING), first = Math.Min(rec.Length, RING - at);
            view.WriteArray(DATA_AT + at, rec, 0, first);
            if (first < rec.Length) view.WriteArray(DATA_AT, rec, first, rec.Length - first);
            wpos += rec.Length;
            tell = true; Sent++;
            if ((flags & LAST) != 0) { order.Dequeue(); pend.Remove(name); cur = null; }
            else curAt += n;
        }
    }

    bool Take(long written)
    {
        long len = written - rpos;
        if (len == 0) return true;
        if (len < 0 || len > RING) return false;
        var b = new byte[len];
        int at = (int)(rpos % RING), first = (int)Math.Min(len, RING - at);
        view.ReadArray(DATA_AT + RING + at, b, 0, first);
        if (first < len) view.ReadArray(DATA_AT + RING, b, first, (int)len - first);
        int i = 0;
        while (i < b.Length)
        {
            if (b.Length - i < 7) return false;
            int rest = BitConverter.ToInt32(b, i), flags = b[i + 4], nl = b[i + 5] | b[i + 6] << 8;
            if (rest < 3 + nl || rest > b.Length - i - 4) return false;
            string name = Encoding.UTF8.GetString(b, i + 7, nl);
            int p = i + 7 + nl, n = rest - 3 - nl;
            i += 4 + rest;
            Got++;
            if ((flags & GONE) != 0) { fromGame.Remove(name); parts.Remove(name); continue; }
            string text;
            if ((flags & (FIRST | LAST)) == (FIRST | LAST)) { parts.Remove(name); text = Encoding.UTF8.GetString(b, p, n); }
            else
            {
                MemoryStream ms;
                if ((flags & FIRST) != 0) parts[name] = new MemoryStream();
                if (!parts.TryGetValue(name, out ms) || ms.Length + n > MAX_TEXT) return false;
                ms.Write(b, p, n);
                if ((flags & LAST) == 0) continue;
                parts.Remove(name);
                text = Encoding.UTF8.GetString(ms.GetBuffer(), 0, (int)ms.Length);
            }
            if ((flags & CMD) != 0) cmds.Enqueue(text); else fromGame[name] = text;
        }
        rpos = written;
        tell = true;
        return true;
    }

    // ---- what the game wrote (main loop only) ----
    public string Get(string name) { string s; return fromGame.TryGetValue(name, out s) ? s : null; }
    public IEnumerable<KeyValuePair<string, string>> FromGame { get { return fromGame; } }
    // (the game went back to files while it still counts as connected: its newer file takes the place of what it said here)
    public void Adopt(string name, string text) { fromGame[name] = text; }
    public string NextCommand() { return cmds.Count > 0 ? cmds.Dequeue() : null; }
}
