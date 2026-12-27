using System.Runtime.InteropServices;
using System.Text;

namespace HammerdeckWin.Platform;

// The real IPlatform: foreground hook + a hidden window for session/power
// notifications. Must be created on the UI thread (both deliver through its
// message loop, so every event below already arrives on that thread).
internal sealed class WindowsPlatform : IPlatform
{
    private readonly ForegroundTracker _apps;
    private readonly ForegroundWatcher _foreground;
    private readonly SystemEventWindow _events;
    private readonly WindowsKeyboard _keyboard;

    public event Action<AppInfo>? AppActivated;
    public event Action<string>? SystemEvent;
    public event Action? SessionEnding;
    /// <summary>Another process asked this one to quit (Hammerdeck.exe --quit).</summary>
    public event Action? QuitRequested;

    private readonly Action<string> _log;
    private string? _cacheDir;

    public WindowsPlatform(IScheduler scheduler, Action<string> log)
    {
        _log = log;
        HomeDir = Slashes(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
        DataDir = Slashes(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Hammerdeck"));
        Directory.CreateDirectory(DataDir);

        _apps = new ForegroundTracker(Win32.GetForegroundWindow, AppIdentity.Resolve, scheduler,
            app => AppActivated?.Invoke(app));
        _apps.Reset();
        _foreground = new ForegroundWatcher(_apps.OnForeground);
        _events = new SystemEventWindow(e => SystemEvent?.Invoke(e), () => SessionEnding?.Invoke(),
            () => QuitRequested?.Invoke());
        _keyboard = new WindowsKeyboard(log);
        Clipboard = new WindowsClipboard(_events.Handle);
    }

    public IKeyboard Keyboard => _keyboard;
    /// <inheritdoc cref="WindowsKeyboard.CapsIsHyper"/>
    public bool CapsIsHyper { get => _keyboard.CapsIsHyper; set => _keyboard.CapsIsHyper = value; }

    /// <inheritdoc cref="CapsKeys.Reset"/>
    public void ForgetCaps() => _keyboard.ForgetCaps();
    public IClipboard Clipboard { get; }
    public long FocusedWindow() => Win32.GetForegroundWindow().ToInt64();

    public string HomeDir { get; }
    public string DataDir { get; }

    // Lua code builds paths with "/", which Windows accepts; keep the host's own
    // answers in the same form so joined paths do not mix separators.
    internal static string Slashes(string path) => path.Replace('\\', '/');

    public double IdleSeconds()
    {
        var info = new Win32.LASTINPUTINFO { cbSize = (uint)Marshal.SizeOf<Win32.LASTINPUTINFO>() };
        if (!Win32.GetLastInputInfo(ref info)) return 0;
        uint idleMs = unchecked((uint)Environment.TickCount - info.dwTime);
        return idleMs / 1000.0;
    }

    public AppInfo? FrontmostApp() => _apps.Current();

    /// <summary>A new runtime is about to start (Reload): see ForegroundTracker.Reset.</summary>
    public void ResetForeground() => _apps.Reset();

    public string? FocusedWindowTitle()
    {
        var hwnd = Win32.GetForegroundWindow();
        if (hwnd == IntPtr.Zero) return null;
        int len = Win32.GetWindowTextLength(hwnd);
        if (len <= 0) return null;
        var sb = new StringBuilder(len + 1);
        Win32.GetWindowText(hwnd, sb, sb.Capacity);
        return sb.ToString();
    }

    // Under LocalAppData: it does not roam, and nothing in it matters. macOS empties
    // its cache folder by itself; here the old files go when the app starts.
    public string CacheDir
    {
        get
        {
            if (_cacheDir != null) return _cacheDir;
            var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Hammerdeck", "cache");
            Directory.CreateDirectory(dir);
            RemoveOldFiles(dir, days: 30);
            return _cacheDir = Slashes(dir);
        }
    }

    internal static void RemoveOldFiles(string dir, int days)
    {
        foreach (var file in Directory.GetFiles(dir))
        {
            try { if (File.GetLastWriteTime(file) < DateTime.Now.AddDays(-days)) File.Delete(file); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    public bool LockScreen() => Power.Lock(_log);
    public void StartScreensaver() => Power.StartScreensaver(_events.Handle, _log);
    public void SystemSleep() => Power.Sleep(_log);
    public bool SetWallpaper(string path, bool primaryOnly) => Wallpaper.Set(path, primaryOnly, _log);

    public void Dispose()
    {
        _foreground.Dispose();
        _apps.Dispose();
        _keyboard.Dispose();
        _events.Dispose();
    }

    private sealed class ForegroundWatcher : IDisposable
    {
        private readonly Win32.WinEventDelegate _proc;   // held: the hook calls it after we return
        private readonly Action<IntPtr> _onForeground;
        private IntPtr _hook;

        public ForegroundWatcher(Action<IntPtr> onForeground)
        {
            _onForeground = onForeground;
            _proc = (_, _, hwnd, _, _, _, _) => { if (hwnd != IntPtr.Zero) _onForeground(hwnd); };
            _hook = Win32.SetWinEventHook(Win32.EVENT_SYSTEM_FOREGROUND, Win32.EVENT_SYSTEM_FOREGROUND,
                IntPtr.Zero, _proc, 0, 0, Win32.WINEVENT_OUTOFCONTEXT | Win32.WINEVENT_SKIPOWNPROCESS);
        }

        public void Dispose()
        {
            if (_hook != IntPtr.Zero) Win32.UnhookWinEvent(_hook);
            _hook = IntPtr.Zero;
        }
    }

    // A hidden top-level window (not message-only: suspend/resume is BROADCAST,
    // and message-only windows do not receive broadcasts). What the notifications
    // mean together is PresenceTracker's business.
    private sealed class SystemEventWindow : NativeWindow, IDisposable
    {
        private readonly Action<string> _emit;
        private readonly PresenceTracker _presence;
        private readonly Action _sessionEnding;
        private readonly Action _quit;
        private readonly IntPtr _powerNotify;

        public SystemEventWindow(Action<string> emit, Action sessionEnding, Action quit)
        {
            _emit = emit;
            _presence = new PresenceTracker(emit);
            _sessionEnding = sessionEnding;
            _quit = quit;
            CreateHandle(new CreateParams { Caption = RunningCopy.WindowTitle });
            Win32.WTSRegisterSessionNotification(Handle, Win32.NOTIFY_FOR_THIS_SESSION);
            var guid = Win32.GUID_CONSOLE_DISPLAY_STATE;
            _powerNotify = Win32.RegisterPowerSettingNotification(Handle, ref guid, Win32.DEVICE_NOTIFY_WINDOW_HANDLE);
        }

        protected override void WndProc(ref Message m)
        {
            switch (m.Msg)
            {
                case Win32.WM_WTSSESSION_CHANGE:
                    switch ((int)m.WParam)
                    {
                        case Win32.WTS_SESSION_LOCK: _presence.Locked(); break;
                        case Win32.WTS_SESSION_UNLOCK: _presence.Unlocked(); break;
                    }
                    break;

                case Win32.WM_POWERBROADCAST:
                    switch ((int)m.WParam)
                    {
                        // PBT_APMRESUMEAUTOMATIC is left out: it comes on EVERY resume,
                        // unattended ones included. PBT_APMRESUMESUSPEND follows it when
                        // a user is there.
                        case Win32.PBT_APMSUSPEND: _presence.Suspending(); break;
                        case Win32.PBT_APMRESUMESUSPEND: _presence.ResumedByUser(); break;
                        case Win32.PBT_POWERSETTINGCHANGE:
                            // POWERBROADCAST_SETTING { GUID PowerSetting; DWORD DataLength; BYTE Data[] }
                            var setting = Marshal.PtrToStructure<Guid>(m.LParam);
                            if (setting == Win32.GUID_CONSOLE_DISPLAY_STATE)
                            {
                                int state = Marshal.ReadInt32(m.LParam, 20);
                                if (state == 0) _presence.DisplayOff();
                                else if (state == 1) _presence.DisplayOn();   // 2 = dimmed: no change
                            }
                            break;
                    }
                    m.Result = new IntPtr(1);
                    return;

                case Win32.WM_DISPLAYCHANGE:
                    _emit("screenChanged");
                    break;

                case RunningCopy.WM_QUIT_PLEASE:
                    _quit();
                    return;

                case Win32.WM_QUERYENDSESSION:
                    m.Result = new IntPtr(1);
                    return;

                case Win32.WM_ENDSESSION:
                    if (m.WParam != IntPtr.Zero) _sessionEnding();
                    m.Result = IntPtr.Zero;
                    return;
            }
            base.WndProc(ref m);
        }

        public void Dispose()
        {
            if (Handle == IntPtr.Zero) return;
            Win32.WTSUnRegisterSessionNotification(Handle);
            if (_powerNotify != IntPtr.Zero) Win32.UnregisterPowerSettingNotification(_powerNotify);
            DestroyHandle();
        }
    }
}
