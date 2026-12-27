using System.ComponentModel;
using System.Runtime.InteropServices;

namespace HammerdeckWin.Platform;

/// <summary>Global shortcuts (RegisterHotKey) and key presses for the app in front (SendInput).</summary>
internal sealed class WindowsKeyboard : NativeWindow, IKeyboard, IDisposable
{
    private readonly Action<string> _log;
    private readonly Dictionary<int, (Modifiers Modifiers, int Key, Action Pressed)> _shortcuts = new();
    private readonly int _level = Win32.IntegrityLevel((uint)Environment.ProcessId) ?? 0;
    private int _lastId;
    private CapsHook? _caps;

    public WindowsKeyboard(Action<string> log)
    {
        _log = log;
        CreateHandle(new CreateParams { Parent = Win32.HWND_MESSAGE });
    }

    public IDisposable Register(Modifiers modifiers, int key, Action pressed)
    {
        int id = ++_lastId;
        if (!Win32.RegisterHotKey(Handle, id, (uint)modifiers | Win32.MOD_NOREPEAT, (uint)key))
        {
            var error = new Win32Exception();
            throw new InvalidOperationException(
                error.NativeErrorCode != Win32.ERROR_HOTKEY_ALREADY_REGISTERED ? error.Message
                : IsOurs(modifiers, key) ? "Hammerdeck already uses it"
                : "another program already uses it");
        }
        _shortcuts[id] = (modifiers, key, pressed);
        return new Disposer(() =>
        {
            _shortcuts.Remove(id);
            Win32.UnregisterHotKey(Handle, id);
        });
    }

    public bool IsOurs(Modifiers modifiers, int key) => _shortcuts.Values.Any(s => s.Modifiers == modifiers && s.Key == key);

    protected override void WndProc(ref Message m)
    {
        // One that was still in the queue when its shortcut was given up is no longer in the list.
        if (m.Msg == Win32.WM_HOTKEY && _shortcuts.TryGetValue((int)m.WParam, out var shortcut)) shortcut.Pressed();
        else if (m.Msg == CapsHook.WM_CAPS_KEY) PressedWithCaps((int)m.WParam, repeats: m.LParam != 0);
        else if (m.Msg == CapsHook.WM_CAPS_LOCK) Press(Modifiers.None, CapsKeys.CapsLock);
        else base.WndProc(ref m);
    }

    /// <inheritdoc cref="CapsKeys.Reset"/>
    public void ForgetCaps() => _caps?.Reset();

    /// <summary>Caps Lock, held, is Ctrl+Alt+Shift: what the shared Lua's Hyper (⌃⌥⌘) is here.</summary>
    /// <exception cref="Win32Exception">Windows does not let us have it.</exception>
    public bool CapsIsHyper
    {
        get => _caps != null;
        set
        {
            if (value) _caps ??= new CapsHook(Handle, window => CanReach(window));
            else
            {
                _caps?.Dispose();
                _caps = null;
            }
        }
    }

    // Our own shortcuts are run from here, with no modifier key pressed for anyone to see: an
    // input method would act on a Shift that comes and goes. Any other program gets the keys.
    private void PressedWithCaps(int key, bool repeats)
    {
        var modifiers = KeyNames.Hyper | Held();
        var ours = _shortcuts.Values.Where(s => s.Modifiers == modifiers && s.Key == key).Select(s => s.Pressed).FirstOrDefault();
        if (ours == null) Press(modifiers, key);
        else if (!repeats) ours();
    }

    private static readonly (Modifiers Modifier, int Key)[] ModifierKeys =
    [
        (Modifiers.Win, 0x5B), (Modifiers.Win, 0x5C), (Modifiers.Ctrl, 0x11), (Modifiers.Alt, 0x12), (Modifiers.Shift, 0x10),
    ];

    public Modifiers Held() => ModifierKeys.Where(m => IsDown(m.Key)).Aggregate(Modifiers.None, (all, m) => all | m.Modifier);

    public bool IsDown(int key) => (Win32.GetAsyncKeyState(key) & 0x8000) != 0 || _caps?.Holds(key) == true;

    // A process that will not say (a protected one) is given the benefit of the doubt.
    public bool CanReach(long window)
    {
        Win32.GetWindowThreadProcessId(new IntPtr(window), out var pid);
        return Win32.IntegrityLevel(pid) is not int level || level <= _level;
    }

    public void Press(Modifiers modifiers, int key) => Send(PressInput(modifiers & ~Held(), key));

    internal static Win32.INPUT[] PressInput(Modifiers missing, int key)
    {
        var around = ModifierKeys.Where(m => missing.HasFlag(m.Modifier)).DistinctBy(m => m.Modifier).Select(m => m.Key).ToList();
        return [.. around.Select(k => Key(k, up: false)), Key(key, up: false), Key(key, up: true),
            .. Enumerable.Reverse(around).Select(k => Key(k, up: true))];
    }

    public void Type(string text) => Send(TextInput(text));

    // Characters, not keys, so the layout and an open input method do not matter. Line breaks
    // and tabs are keys: as characters most apps ignore them.
    internal static Win32.INPUT[] TextInput(string text)
    {
        var input = new List<Win32.INPUT>(text.Length * 2);
        foreach (var c in text.ReplaceLineEndings("\n"))
        {
            foreach (var up in new[] { false, true })
            {
                input.Add(c switch
                {
                    '\n' => Key(0x0D, up),
                    '\t' => Key(0x09, up),
                    _ => Input(0, c, Win32.KEYEVENTF_UNICODE, up),
                });
            }
        }
        return input.ToArray();
    }

    // Navigation keys share their codes with the keypad; the flag says it is not that one.
    private static Win32.INPUT Key(int key, bool up) => Input((ushort)key, (ushort)Win32.MapVirtualKey((uint)key, 0),
        key is >= 0x21 and <= 0x28 or 0x2D or 0x2E or 0x5B or 0x5C or 0x6F ? Win32.KEYEVENTF_EXTENDEDKEY : 0, up);

    private static Win32.INPUT Input(ushort key, ushort scan, uint flags, bool up) => new()
    {
        type = Win32.INPUT_KEYBOARD,
        ki = new Win32.KEYBDINPUT { wVk = key, wScan = scan, dwFlags = flags | (up ? Win32.KEYEVENTF_KEYUP : 0) },
    };

    // One call: nothing the user presses meanwhile can land in the middle.
    private void Send(Win32.INPUT[] input)
    {
        if (input.Length == 0) return;
        uint sent = Win32.SendInput((uint)input.Length, input, Marshal.SizeOf<Win32.INPUT>());
        if (sent != input.Length) _log($"keyboard: Windows took {sent} of {input.Length} key events: {new Win32Exception().Message}");
    }

    public void Dispose()
    {
        CapsIsHyper = false;
        foreach (var id in _shortcuts.Keys) Win32.UnregisterHotKey(Handle, id);
        _shortcuts.Clear();
        DestroyHandle();
    }
}
