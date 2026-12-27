using System.ComponentModel;
using System.Runtime.InteropServices;

namespace HammerdeckWin.Platform;

/// <summary>Watch for the keys of a new shortcut until the result is disposed.</summary>
/// <param name="showing">What is down right now; the key is 0 while only modifiers are.</param>
/// <param name="pressed">A combination, once its key is up again.</param>
internal delegate IDisposable StartRecording(Action<Modifiers, int> showing, Action<Modifiers, int> pressed);

/// <summary>
/// Which keys make up the new shortcut. Nobody else gets them while this runs: not the window,
/// not the program that owns the combination, and not Windows, which would open the Start menu.
/// </summary>
/// <param name="isDown">Whether Windows has a key as pressed, without the event being looked at.</param>
/// <param name="capsIsHyper">Caps Lock counts as Ctrl+Alt+Shift.</param>
internal sealed class RecorderKeys(Func<int, bool> isDown, Func<bool> capsIsHyper)
{
    private static readonly (int Key, Modifiers Modifier)[] ModifierKeys =
    [
        (0xA0, Modifiers.Shift), (0xA1, Modifiers.Shift), (0xA2, Modifiers.Ctrl), (0xA3, Modifiers.Ctrl),
        (0xA4, Modifiers.Alt), (0xA5, Modifiers.Alt), (0x5B, Modifiers.Win), (0x5C, Modifiers.Win),
    ];

    public const int Escape = 0x1B;

    private readonly HashSet<int> _taken = new();   // pressed since we are here, and not up yet

    /// <summary>The key that is down, with the modifiers it was pressed with; 0 when none is.</summary>
    public int Key { get; private set; }
    public Modifiers Modifiers { get; private set; }

    /// <param name="done">The combination is complete: read it from Key and Modifiers.</param>
    /// <returns>True when nobody else may see the event.</returns>
    public bool Take(int key, bool down, out bool done)
    {
        done = false;
        if (down)
        {
            // One that was down before (Enter, on the button that started this) only repeats. Its
            // release is Windows' business, or the key would stay down for everybody.
            if (_taken.Contains(key) || isDown(key)) return true;
            _taken.Add(key);
            // Whatever else is down, or was let go of unseen: there is always a way out.
            if (key == Escape) (Key, Modifiers) = (Escape, Modifiers.None);
            else if (Key == 0)
            {
                Modifiers = Held();
                if (!IsModifier(key)) Key = key;
            }
            return true;
        }
        if (!_taken.Remove(key)) return false;
        if (key == Key) done = true;
        else if (Key == 0) Modifiers = Held();
        return true;
    }

    /// <summary>Ready for the next one.</summary>
    public void Clear() => (Key, Modifiers) = (0, Held());

    private bool IsModifier(int key) => key == CapsKeys.CapsLock ? capsIsHyper() : ModifierKeys.Any(m => m.Key == key);

    private Modifiers Held() => ModifierKeys.Where(m => _taken.Contains(m.Key) || isDown(m.Key))
        .Aggregate(_taken.Contains(CapsKeys.CapsLock) && capsIsHyper() ? KeyNames.Hyper : Modifiers.None, (all, m) => all | m.Modifier);
}

/// <summary>
/// The real <see cref="StartRecording"/>: a keyboard hook, for the few seconds it takes. A
/// combination that some program has registered never reaches a window as a key press.
/// </summary>
internal sealed class ShortcutRecorder : IDisposable
{
    private readonly RecorderKeys _keys;
    private readonly IScheduler _scheduler;
    private readonly Action<Modifiers, int> _showing, _pressed;
    private readonly Win32.HookProc _onKey;   // held: Windows calls it after we return
    private IntPtr _hook;

    /// <exception cref="Win32Exception">Windows refused the hook.</exception>
    public ShortcutRecorder(IScheduler scheduler, Func<bool> capsIsHyper, Action<Modifiers, int> showing, Action<Modifiers, int> pressed)
    {
        _keys = new RecorderKeys(key => (Win32.GetAsyncKeyState(key) & 0x8000) != 0, capsIsHyper);
        (_scheduler, _showing, _pressed) = (scheduler, showing, pressed);
        _onKey = OnKey;
        _hook = Win32.SetWindowsHookEx(Win32.WH_KEYBOARD_LL, _onKey, Win32.GetModuleHandle(null), 0);
        if (_hook == IntPtr.Zero) throw new Win32Exception();
    }

    internal IntPtr OnKey(int code, IntPtr message, IntPtr data)
    {
        if (code == 0 && _hook != IntPtr.Zero)
        {
            var e = Marshal.PtrToStructure<Win32.KBDLLHOOKSTRUCT>(data);
            bool taken = _keys.Take((int)e.vkCode, (e.flags & Win32.LLKHF_UP) == 0, out var done);
            var (modifiers, key) = (_keys.Modifiers, _keys.Key);
            if (done) _keys.Clear();
            // Posted: Windows waits for this to return before any other program gets a key.
            if (taken) _scheduler.Post(() => { if (_hook != IntPtr.Zero) (done ? _pressed : _showing)(modifiers, key); });
            if (taken) return 1;
        }
        return Win32.CallNextHookEx(IntPtr.Zero, code, message, data);
    }

    public void Dispose()
    {
        if (_hook != IntPtr.Zero) Win32.UnhookWindowsHookEx(_hook);
        _hook = IntPtr.Zero;
    }
}
