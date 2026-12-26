using System.ComponentModel;
using System.Runtime.InteropServices;

namespace HammerdeckWin.Platform;

/// <summary>
/// The keyboard hook that takes over Caps Lock (macOS: CapsHyperTap.swift). It has a thread of
/// its own: every key press in Windows waits for the answer, and a hook that is slow a few times
/// is dropped without a word, so nothing the UI thread does may be in the way. The work itself
/// is posted to <paramref name="window"/>.
/// </summary>
internal sealed class CapsHook : IDisposable
{
    /// <summary>A key was pressed with Caps Lock held: the key, and 1 when it repeats.</summary>
    public const int WM_CAPS_KEY = 0x8002;   // WM_APP + 2
    /// <summary>Caps Lock was tapped twice.</summary>
    public const int WM_CAPS_LOCK = 0x8003;

    private readonly IntPtr _window;
    private readonly Func<IntPtr, bool> _canReach;
    private readonly CapsKeys _keys = new(key => (Win32.GetAsyncKeyState(key) & 0x8000) != 0);
    private readonly Win32.HookProc _onKey;                // held: Windows calls them after we return
    private readonly Win32.WinEventDelegate _onSwitch;
    private readonly Thread _thread;
    private readonly ManualResetEventSlim _started = new();
    private uint _threadId;
    private Win32Exception? _refused;

    /// <param name="canReach">False for a window whose keys Windows keeps from us.</param>
    /// <exception cref="Win32Exception">Windows refused the hook.</exception>
    public CapsHook(IntPtr window, Func<IntPtr, bool> canReach)
    {
        _window = window;
        _canReach = canReach;
        _onKey = OnKey;
        _onSwitch = OnSwitch;
        _thread = new Thread(Run) { IsBackground = true, Name = "Caps Lock", Priority = ThreadPriority.AboveNormal };
        _thread.Start();
        _started.Wait();
        if (_refused != null) throw _refused;
    }

    public bool Holds(int key) => _keys.Holds(key);

    /// <inheritdoc cref="CapsKeys.Reset"/>
    public void Reset() => _keys.Reset();

    private void Run()
    {
        _threadId = Win32.GetCurrentThreadId();
        var hook = Win32.SetWindowsHookEx(Win32.WH_KEYBOARD_LL, _onKey, Win32.GetModuleHandle(null), 0);
        if (hook == IntPtr.Zero) _refused = new Win32Exception();
        var switches = new[] { Win32.EVENT_SYSTEM_FOREGROUND, Win32.EVENT_SYSTEM_DESKTOPSWITCH }
            .Select(e => Win32.SetWinEventHook(e, e, IntPtr.Zero, _onSwitch, 0, 0, Win32.WINEVENT_OUTOFCONTEXT)).ToList();
        _started.Set();
        // Both kinds of hook are called from inside GetMessage.
        while (hook != IntPtr.Zero && Win32.GetMessage(out _, IntPtr.Zero, 0, 0) > 0) { }
        foreach (var s in switches) Win32.UnhookWinEvent(s);
        if (hook != IntPtr.Zero) Win32.UnhookWindowsHookEx(hook);
    }

    internal IntPtr OnKey(int code, IntPtr message, IntPtr data)
    {
        if (code == 0)
        {
            var e = Marshal.PtrToStructure<Win32.KBDLLHOOKSTRUCT>(data);
            // Keys that a program sends mean what they say; our own are among them.
            if ((e.flags & Win32.LLKHF_INJECTED) == 0)
            {
                var answer = _keys.Decide((int)e.vkCode, (e.flags & Win32.LLKHF_UP) == 0, e.time);
                if (answer is CapsKeys.Answer.Press or CapsKeys.Answer.Repeat)
                    Win32.PostMessage(_window, WM_CAPS_KEY, new IntPtr(e.vkCode), answer == CapsKeys.Answer.Repeat ? 1 : 0);
                else if (answer == CapsKeys.Answer.Lock) Win32.PostMessage(_window, WM_CAPS_LOCK, 0, 0);
                if (answer != CapsKeys.Answer.Pass) return 1;
            }
        }
        return Win32.CallNextHookEx(IntPtr.Zero, code, message, data);
    }

    // The lock screen, a prompt for administrator rights and a program that runs as administrator
    // keep their keys to themselves, a Caps Lock coming up included.
    private void OnSwitch(IntPtr hook, uint e, IntPtr window, int obj, int child, uint thread, uint time)
    {
        if (e == Win32.EVENT_SYSTEM_DESKTOPSWITCH || !_canReach(window)) _keys.Reset();
    }

    public void Dispose()
    {
        Win32.PostThreadMessage(_threadId, Win32.WM_QUIT, 0, 0);
        _thread.Join();
        _started.Dispose();
    }
}
