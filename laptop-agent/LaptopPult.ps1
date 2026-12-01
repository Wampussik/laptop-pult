# LaptopPult agent: receives remote-control commands from the TV app over WebSocket
# and turns them into mouse / keyboard input on this Windows machine.
# Run via LaptopPult.cmd (visible console) or install.cmd (autostart, hidden).
param(
    [int]$Port = 8765,
    [int]$Monitor = -1,  # -1 = primary monitor, 0..N = index in [System.Windows.Forms.Screen]::AllScreens
    [switch]$DryRun      # log commands instead of injecting input (for testing)
)

$ErrorActionPreference = 'Stop'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { $env:TEMP }
$logPath = Join-Path $here 'LaptopPult.log'

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace LaptopPult
{
    public static class Input
    {
        [StructLayout(LayoutKind.Sequential)]
        struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
        [StructLayout(LayoutKind.Sequential)]
        struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
        [StructLayout(LayoutKind.Explicit)]
        struct InputUnion { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
        [StructLayout(LayoutKind.Sequential)]
        struct INPUT { public uint type; public InputUnion u; }

        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
        [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
        [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
        [DllImport("user32.dll")] static extern uint SendInput(uint count, INPUT[] inputs, int size);
        [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint mapType);

        const uint INPUT_MOUSE = 0, INPUT_KEYBOARD = 1;
        const uint MOUSEEVENTF_MOVE = 0x1, MOUSEEVENTF_WHEEL = 0x800, MOUSEEVENTF_HWHEEL = 0x1000;
        const uint KEYEVENTF_EXTENDEDKEY = 0x1, KEYEVENTF_KEYUP = 0x2, KEYEVENTF_UNICODE = 0x4;

        static readonly object sync = new object();
        static readonly HashSet<string> pressedButtons = new HashSet<string>();
        static int monitorIndex = -1;

        public static void Init(int monitor)
        {
            // Per-monitor DPI awareness so screen bounds and SetCursorPos use physical pixels.
            try { if (!SetProcessDpiAwarenessContext(new IntPtr(-4))) SetProcessDPIAware(); }
            catch (EntryPointNotFoundException) { SetProcessDPIAware(); }
            monitorIndex = monitor;
        }

        static Screen Target()
        {
            Screen[] all = Screen.AllScreens;
            if (monitorIndex >= 0 && monitorIndex < all.Length) return all[monitorIndex];
            return Screen.PrimaryScreen;
        }

        public static string MonitorInfo()
        {
            Screen[] all = Screen.AllScreens;
            Screen t = Target();
            int idx = Array.IndexOf(all, t);
            for (int i = 0; i < all.Length; i++) if (all[i].DeviceName == t.DeviceName) idx = i;
            return (idx + 1) + "/" + all.Length + " " + t.Bounds.Width + "x" + t.Bounds.Height + (t.Primary ? " primary" : "");
        }

        public static string NextMonitor()
        {
            lock (sync)
            {
                Screen[] all = Screen.AllScreens;
                int cur = monitorIndex;
                if (cur < 0) for (int i = 0; i < all.Length; i++) if (all[i].Primary) cur = i;
                monitorIndex = (cur + 1) % all.Length;
                return MonitorInfo();
            }
        }

        public static void MoveAbs(double nx, double ny)
        {
            lock (sync)
            {
                System.Drawing.Rectangle b = Target().Bounds;
                nx = Math.Max(0, Math.Min(1, nx));
                ny = Math.Max(0, Math.Min(1, ny));
                int x = b.Left + (int)Math.Round(nx * (b.Width - 1));
                int y = b.Top + (int)Math.Round(ny * (b.Height - 1));
                SetCursorPos(x, y);
            }
        }

        static void Mouse(uint flags, int dx, int dy, int data)
        {
            INPUT[] inp = new INPUT[1];
            inp[0].type = INPUT_MOUSE;
            inp[0].u.mi.dx = dx;
            inp[0].u.mi.dy = dy;
            inp[0].u.mi.mouseData = unchecked((uint)data);
            inp[0].u.mi.dwFlags = flags;
            SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
        }

        public static void MoveRel(int dx, int dy) { lock (sync) Mouse(MOUSEEVENTF_MOVE, dx, dy, 0); }
        public static void Wheel(int delta) { lock (sync) Mouse(MOUSEEVENTF_WHEEL, 0, 0, delta); }
        public static void HWheel(int delta) { lock (sync) Mouse(MOUSEEVENTF_HWHEEL, 0, 0, delta); }

        static uint ButtonFlag(string b, bool down)
        {
            switch (b)
            {
                case "r": return down ? 0x8u : 0x10u;
                case "m": return down ? 0x20u : 0x40u;
                default: return down ? 0x2u : 0x4u;
            }
        }

        public static void Button(string b, bool down)
        {
            lock (sync)
            {
                if (down) pressedButtons.Add(b); else pressedButtons.Remove(b);
                Mouse(ButtonFlag(b, down), 0, 0, 0);
            }
        }

        public static void Click(string b) { Button(b, true); Button(b, false); }

        public static void ReleaseAll()
        {
            lock (sync)
            {
                foreach (string b in new List<string>(pressedButtons)) Mouse(ButtonFlag(b, false), 0, 0, 0);
                pressedButtons.Clear();
            }
        }

        static bool IsExtended(ushort vk)
        {
            return (vk >= 0x21 && vk <= 0x28) || vk == 0x2D || vk == 0x2E || vk == 0x5B || vk == 0x5C
                || vk == 0xA3 || vk == 0xA5 || (vk >= 0xAD && vk <= 0xB7);
        }

        static INPUT KeyInput(ushort vk, bool up)
        {
            INPUT i = new INPUT();
            i.type = INPUT_KEYBOARD;
            i.u.ki.wVk = vk;
            i.u.ki.wScan = (ushort)MapVirtualKey(vk, 0);
            i.u.ki.dwFlags = (up ? KEYEVENTF_KEYUP : 0) | (IsExtended(vk) ? KEYEVENTF_EXTENDEDKEY : 0);
            return i;
        }

        public static void Key(ushort vk, bool down, bool up)
        {
            lock (sync)
            {
                List<INPUT> list = new List<INPUT>();
                if (down) list.Add(KeyInput(vk, false));
                if (up) list.Add(KeyInput(vk, true));
                SendInput((uint)list.Count, list.ToArray(), Marshal.SizeOf(typeof(INPUT)));
            }
        }

        public static void Combo(ushort[] vks)
        {
            lock (sync)
            {
                List<INPUT> list = new List<INPUT>();
                foreach (ushort vk in vks) list.Add(KeyInput(vk, false));
                for (int i = vks.Length - 1; i >= 0; i--) list.Add(KeyInput(vks[i], true));
                SendInput((uint)list.Count, list.ToArray(), Marshal.SizeOf(typeof(INPUT)));
            }
        }

        public static void Text(string text)
        {
            lock (sync)
            {
                List<INPUT> list = new List<INPUT>();
                foreach (char c in text)
                {
                    if (c == '\n') { list.Add(KeyInput(0x0D, false)); list.Add(KeyInput(0x0D, true)); continue; }
                    for (int up = 0; up < 2; up++)
                    {
                        INPUT i = new INPUT();
                        i.type = INPUT_KEYBOARD;
                        i.u.ki.wScan = c;
                        i.u.ki.dwFlags = KEYEVENTF_UNICODE | (up == 1 ? KEYEVENTF_KEYUP : 0);
                        list.Add(i);
                    }
                }
                if (list.Count > 0) SendInput((uint)list.Count, list.ToArray(), Marshal.SizeOf(typeof(INPUT)));
            }
        }
    }

    public static class Server
    {
        static string logPath;
        static readonly object logLock = new object();
        static readonly CultureInfo Inv = CultureInfo.InvariantCulture;

        public static void Log(string s)
        {
            string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + "  " + s;
            lock (logLock)
            {
                Console.WriteLine(line);
                try { File.AppendAllText(logPath, line + Environment.NewLine); } catch { }
            }
        }

        static bool dryRun;
        static DateTime lastMoveLog = DateTime.MinValue;

        public static void Run(int port, int monitor, string log, bool dry)
        {
            logPath = log;
            dryRun = dry;
            if (dryRun) Log("DRY RUN: commands are logged, no input is injected");
            Input.Init(monitor);
            TcpListener listener = new TcpListener(IPAddress.Any, port);
            listener.Start();
            Log("LaptopPult started on port " + port + ", host " + Dns.GetHostName() + ", monitor " + Input.MonitorInfo());
            foreach (IPAddress ip in Dns.GetHostAddresses(Dns.GetHostName()))
                if (ip.AddressFamily == AddressFamily.InterNetwork) Log("  address: " + ip);
            while (true)
            {
                TcpClient c = listener.AcceptTcpClient();
                c.NoDelay = true;
                Thread t = new Thread(Handle);
                t.IsBackground = true;
                t.Start(c);
            }
        }

        static void Handle(object o)
        {
            TcpClient c = (TcpClient)o;
            string remote = c.Client.RemoteEndPoint.ToString();
            bool ws = false;
            try
            {
                using (c)
                {
                    NetworkStream s = c.GetStream();
                    string head = ReadHeaders(s);
                    if (head == null) return;
                    string key = null;
                    foreach (string line in head.Split(new string[] { "\r\n" }, StringSplitOptions.None))
                        if (line.StartsWith("sec-websocket-key:", StringComparison.OrdinalIgnoreCase))
                            key = line.Substring(18).Trim();

                    if (key == null)
                    {
                        // Plain HTTP: used by the TV app to discover the agent on the network.
                        string body = "{\"app\":\"LaptopPult\",\"host\":\"" + Dns.GetHostName() + "\"}";
                        byte[] resp = Encoding.UTF8.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                            + "Access-Control-Allow-Origin: *\r\nContent-Length: " + Encoding.UTF8.GetByteCount(body)
                            + "\r\nConnection: close\r\n\r\n" + body);
                        s.Write(resp, 0, resp.Length);
                        return;
                    }

                    string accept;
                    using (SHA1 sha = SHA1.Create())
                        accept = Convert.ToBase64String(sha.ComputeHash(Encoding.ASCII.GetBytes(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")));
                    byte[] hs = Encoding.ASCII.GetBytes("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                        + "Connection: Upgrade\r\nSec-WebSocket-Accept: " + accept + "\r\n\r\n");
                    s.Write(hs, 0, hs.Length);
                    ws = true;
                    Log("connected: " + remote);

                    string msg;
                    while ((msg = ReadFrame(s)) != null)
                    {
                        foreach (string cmd in msg.Split('\n'))
                        {
                            if (cmd.Length == 0) continue;
                            string reply;
                            try { reply = Execute(cmd); }
                            catch (Exception e) { reply = "err " + e.Message; Log("command '" + cmd + "' failed: " + e.Message); }
                            if (reply != null) SendText(s, reply);
                        }
                    }
                }
            }
            catch (Exception e)
            {
                if (ws) Log("client " + remote + " error: " + e.Message);
            }
            finally
            {
                if (ws)
                {
                    Input.ReleaseAll();
                    Log("disconnected: " + remote);
                }
            }
        }

        static ushort Vk(string s)
        {
            return s.StartsWith("0x", StringComparison.OrdinalIgnoreCase)
                ? Convert.ToUInt16(s.Substring(2), 16)
                : ushort.Parse(s, Inv);
        }

        // Protocol: one command per line, space separated.
        //   m <x> <y>      absolute move, normalized 0..1 on the target monitor
        //   r <dx> <dy>    relative move in pixels
        //   d|u|c <l|r|m>  mouse button down / up / click
        //   w <delta>      vertical wheel (120 = one notch up), h <delta> horizontal
        //   k <vk>         key press; kd / ku <vk> = key down / up only
        //   combo <vk>...  press keys in order, release in reverse (e.g. combo 0x12 0x09 = Alt+Tab)
        //   t <text>       type unicode text
        //   osk            toggle Windows on-screen keyboard
        //   mon            switch to the next monitor
        //   hello / ping   handshake / keepalive
        static string Execute(string cmd)
        {
            string[] p = cmd.Split(' ');
            if (dryRun && p[0] != "hello" && p[0] != "ping" && p[0] != "log" && p[0] != "mon")
            {
                // Moves arrive ~60 times per second; log at most a few per second.
                if (p[0] != "m" || (DateTime.Now - lastMoveLog).TotalMilliseconds > 500)
                {
                    lastMoveLog = DateTime.Now;
                    Log("dry: " + cmd);
                }
                return null;
            }
            switch (p[0])
            {
                case "m": Input.MoveAbs(double.Parse(p[1], Inv), double.Parse(p[2], Inv)); return null;
                case "r": Input.MoveRel(int.Parse(p[1], Inv), int.Parse(p[2], Inv)); return null;
                case "d": Input.Button(p[1], true); return null;
                case "u": Input.Button(p[1], false); return null;
                case "c": Input.Click(p[1]); return null;
                case "w": Input.Wheel(int.Parse(p[1], Inv)); return null;
                case "h": Input.HWheel(int.Parse(p[1], Inv)); return null;
                case "k": Input.Key(Vk(p[1]), true, true); return null;
                case "kd": Input.Key(Vk(p[1]), true, false); return null;
                case "ku": Input.Key(Vk(p[1]), false, true); return null;
                case "combo":
                    ushort[] vks = new ushort[p.Length - 1];
                    for (int i = 1; i < p.Length; i++) vks[i - 1] = Vk(p[i]);
                    Input.Combo(vks);
                    return null;
                case "t": Input.Text(cmd.Length > 2 ? cmd.Substring(2) : ""); return null;
                case "osk": ToggleOsk(); return null;
                case "mon": return "mon " + Input.NextMonitor();
                case "hello": return "hello " + Dns.GetHostName() + " " + Input.MonitorInfo();
                case "ping": return "pong";
                case "log": Log("tv: " + (cmd.Length > 4 ? cmd.Substring(4) : "")); return null;
            }
            return "err unknown command " + p[0];
        }

        static void ToggleOsk()
        {
            Process[] running = Process.GetProcessesByName("osk");
            if (running.Length > 0)
            {
                foreach (Process pr in running) { try { pr.Kill(); } catch { } }
                return;
            }
            string sys = Environment.GetFolderPath(Environment.SpecialFolder.System);
            // A 32-bit host is redirected away from System32, where osk.exe lives; Sysnative bypasses that.
            string sysnative = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Sysnative");
            string exe = File.Exists(Path.Combine(sysnative, "osk.exe")) ? Path.Combine(sysnative, "osk.exe") : Path.Combine(sys, "osk.exe");
            ProcessStartInfo psi = new ProcessStartInfo(exe);
            psi.UseShellExecute = true;
            Process.Start(psi);
        }

        static string ReadHeaders(Stream s)
        {
            StringBuilder sb = new StringBuilder();
            int b;
            while ((b = s.ReadByte()) != -1)
            {
                sb.Append((char)b);
                if (sb.Length >= 4 && sb[sb.Length - 1] == '\n' && sb[sb.Length - 2] == '\r'
                    && sb[sb.Length - 3] == '\n' && sb[sb.Length - 4] == '\r')
                    return sb.ToString();
                if (sb.Length > 16384) return null;
            }
            return null;
        }

        static byte[] ReadExact(Stream s, int n)
        {
            byte[] buf = new byte[n];
            int off = 0;
            while (off < n)
            {
                int r = s.Read(buf, off, n - off);
                if (r <= 0) return null;
                off += r;
            }
            return buf;
        }

        static string ReadFrame(Stream s)
        {
            MemoryStream msg = new MemoryStream();
            while (true)
            {
                byte[] h = ReadExact(s, 2);
                if (h == null) return null;
                bool fin = (h[0] & 0x80) != 0;
                int op = h[0] & 0x0F;
                bool masked = (h[1] & 0x80) != 0;
                long len = h[1] & 0x7F;
                if (len == 126)
                {
                    byte[] e = ReadExact(s, 2);
                    if (e == null) return null;
                    len = (e[0] << 8) | e[1];
                }
                else if (len == 127)
                {
                    byte[] e = ReadExact(s, 8);
                    if (e == null) return null;
                    len = 0;
                    for (int i = 0; i < 8; i++) len = (len << 8) | e[i];
                }
                if (len > (1 << 20)) return null;
                byte[] mask = null;
                if (masked) { mask = ReadExact(s, 4); if (mask == null) return null; }
                byte[] payload = ReadExact(s, (int)len);
                if (payload == null) return null;
                if (masked) for (int i = 0; i < payload.Length; i++) payload[i] ^= mask[i % 4];

                if (op == 8) { SendFrame(s, 8, new byte[0]); return null; }
                if (op == 9) { SendFrame(s, 10, payload); continue; }
                if (op == 10) continue;
                msg.Write(payload, 0, payload.Length);
                if (fin) return Encoding.UTF8.GetString(msg.ToArray());
            }
        }

        static void SendText(Stream s, string text) { SendFrame(s, 1, Encoding.UTF8.GetBytes(text)); }

        static void SendFrame(Stream s, int op, byte[] payload)
        {
            MemoryStream f = new MemoryStream();
            f.WriteByte((byte)(0x80 | op));
            if (payload.Length < 126) f.WriteByte((byte)payload.Length);
            else if (payload.Length < 65536) { f.WriteByte(126); f.WriteByte((byte)(payload.Length >> 8)); f.WriteByte((byte)payload.Length); }
            else { f.WriteByte(127); for (int i = 7; i >= 0; i--) f.WriteByte((byte)((long)payload.Length >> (8 * i))); }
            f.Write(payload, 0, payload.Length);
            byte[] bytes = f.ToArray();
            lock (s) s.Write(bytes, 0, bytes.Length);
        }
    }
}
'@

try {
    [LaptopPult.Server]::Run($Port, $Monitor, $logPath, $DryRun.IsPresent)
} catch {
    $msg = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff')  FATAL: $($_.Exception.Message)"
    Write-Host $msg
    Add-Content -Path $logPath -Value $msg
    exit 1
}
