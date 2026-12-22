using System.Runtime.InteropServices;
using System.Text;

namespace HammerdeckWin.Platform;

// The real IPlatform: foreground hook + a hidden window for session/power
// notifications. Must be created on the UI thread (both deliver through its
// message loop, so every event below already arrives on that thread).
internal sealed class WindowsPlatform : IPlatform
{
    private readonly ForegroundWatcher _foreground;
    private readonly SystemEventWindow _events;
    private string? _lastAppName;

    public event Action<AppInfo>? AppActivated;
    public event Action<string>? SystemEvent;
    public event Action? SessionEnding;

    public WindowsPlatform()
    {
        HomeDir = Slashes(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
        DataDir = Slashes(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Hammerdeck"));
        Directory.CreateDirectory(DataDir);

        _lastAppName = FrontmostApp()?.Name;
        _foreground = new ForegroundWatcher(OnForeground);
        _events = new SystemEventWindow(e => SystemEvent?.Invoke(e), () => SessionEnding?.Invoke());
    }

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

    public AppInfo? FrontmostApp() => AppIdentity.ForWindow(Win32.GetForegroundWindow());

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

    private void OnForeground(IntPtr hwnd)
    {
        var app = AppIdentity.ForWindow(hwnd);
        if (app == null || app.Name == _lastAppName) return;   // app-level, like NSWorkspace
        _lastAppName = app.Name;
        AppActivated?.Invoke(app);
    }

    public void Dispose()
    {
        _foreground.Dispose();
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
    // and message-only windows do not receive broadcasts).
    //
    // "sleep"/"wake" follow the DISPLAY as well as suspend/resume: on Modern
    // Standby machines the screen turns off and the system idles in connected
    // standby without ever sending PBT_APMSUSPEND. The two sources are folded
    // into one asleep/awake state, so each edge is reported once.
    private sealed class SystemEventWindow : NativeWindow, IDisposable
    {
        private readonly Action<string> _emit;
        private readonly Action _sessionEnding;
        private readonly IntPtr _powerNotify;
        private bool _asleep;

        public SystemEventWindow(Action<string> emit, Action sessionEnding)
        {
            _emit = emit;
            _sessionEnding = sessionEnding;
            CreateHandle(new CreateParams { Caption = "Hammerdeck.SystemEvents" });
            Win32.WTSRegisterSessionNotification(Handle, Win32.NOTIFY_FOR_THIS_SESSION);
            var guid = Win32.GUID_CONSOLE_DISPLAY_STATE;
            _powerNotify = Win32.RegisterPowerSettingNotification(Handle, ref guid, Win32.DEVICE_NOTIFY_WINDOW_HANDLE);
        }

        private void SetAsleep(bool asleep)
        {
            if (asleep == _asleep) return;
            _asleep = asleep;
            _emit(asleep ? "sleep" : "wake");
        }

        protected override void WndProc(ref Message m)
        {
            switch (m.Msg)
            {
                case Win32.WM_WTSSESSION_CHANGE:
                    switch ((int)m.WParam)
                    {
                        case Win32.WTS_SESSION_LOCK: _emit("screenLock"); break;
                        case Win32.WTS_SESSION_UNLOCK: _emit("screenUnlock"); break;
                    }
                    break;

                case Win32.WM_POWERBROADCAST:
                    switch ((int)m.WParam)
                    {
                        case Win32.PBT_APMSUSPEND: SetAsleep(true); break;
                        case Win32.PBT_APMRESUMEAUTOMATIC: SetAsleep(false); break;
                        case Win32.PBT_POWERSETTINGCHANGE:
                            // POWERBROADCAST_SETTING { GUID PowerSetting; DWORD DataLength; BYTE Data[] }
                            var setting = Marshal.PtrToStructure<Guid>(m.LParam);
                            if (setting == Win32.GUID_CONSOLE_DISPLAY_STATE)
                            {
                                int state = Marshal.ReadInt32(m.LParam, 20);
                                if (state == 0) SetAsleep(true);
                                else if (state == 1) SetAsleep(false);   // 2 = dimmed: no change
                            }
                            break;
                    }
                    m.Result = new IntPtr(1);
                    return;

                case Win32.WM_DISPLAYCHANGE:
                    _emit("screenChanged");
                    break;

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
