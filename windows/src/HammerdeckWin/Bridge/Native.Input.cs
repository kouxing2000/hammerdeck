using System.Security.Cryptography;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Bridge;

// Shortcuts, key presses, random numbers (macOS: Native+Triggers.swift, Native+Input.swift).
public sealed partial class Native
{
    private const double KeyPollSeconds = 0.02;
    private const int MaxKeyPolls = 150;   // about 3 s
    private const int TextPart = 200;

    private Chords? _chords;

    private void InstallInput(Dictionary<string, NativeImpl> b)
    {
        var keyboard = _platform.Keyboard;
        _chords = new Chords(keyboard, _scheduler, _panels, _log);

        b["valid_modifiers"] = _ => KeyNames.ModifierNames;
        b["bind_hotkey"] = BindHotkey;
        // bind_chord(mods, key, follows, fn, label, icon)
        b["bind_chord"] = a =>
        {
            var fn = a.Fn(3);
            var chord = _chords.Bind(ModifiersOf(a[0]), a.Str(1), List(a[2]).Select(f => f as string ?? "").ToList(),
                a.OptStr(4) ?? "", () => fn.Invoke());
            return Track(Both(chord, fn));
        };

        b["key_stroke"] = a =>
        {
            var modifiers = ModifiersOf(a[0]);
            int key = KeyNames.ParseKey(a.Str(1));
            var shown = KeyNames.Text(modifiers, a.Str(1));
            if (keyboard.IsOurs(modifiers, key))   // it would start the action that asks for it again, without end
            {
                _log.Log($"keyboard: {shown} not pressed: it is a shortcut of Hammerdeck itself");
                _panels.Alert($"{shown} is a shortcut of Hammerdeck itself, so Hammerdeck cannot press it. Choose another shortcut.");
                return null;
            }
            SendKeys(shown, $"Press {shown} yourself.", modifiers, [() => keyboard.Press(modifiers, key)],
                a[2] as long?, a[3] as long?);
            return null;
        };
        b["type_text"] = a =>
        {
            SendKeys("typing", "", Modifiers.None, TextParts(a.Str(0)).Select(part => (Action)(() => keyboard.Type(part))),
                a[1] as long?, a[2] as long?);
            return null;
        };

        b["random_int"] = a => RandomInt(a.Int(0), a.Int(1), RandomBits);
    }

    // An empty Lua table arrives as an empty map, hence List().
    private static Modifiers ModifiersOf(object? names) => KeyNames.ParseModifiers(List(names).Select(n =>
        n as string ?? throw new ArgumentException("modifiers must be names")));

    // bind_hotkey(mods, key, pressed, released?, shadow?)
    private object? BindHotkey(NativeArgs a)
    {
        var modifiers = ModifiersOf(a[0]);
        int key = KeyNames.ParseKey(a.Str(1));
        // Only the keyboard modes (platform/modal.lua) ask for it. Ignored, it would leave two
        // actions on one combination.
        if (a[4] is true) throw new NotSupportedException("a shortcut that hides another one is not supported on Windows yet");
        var pressed = a.Fn(2);
        var released = a[3] as LuaCallback;

        // Windows reports the press only, so the release has to be watched for.
        IDisposable? watch = null;
        var shortcut = Register(modifiers, a.Str(1), key, () =>
        {
            if (released != null)
            {
                watch?.Dispose();
                watch = _scheduler.Every(KeyPollSeconds, () =>
                {
                    if (_platform.Keyboard.IsDown(key)) return;
                    watch?.Dispose();
                    watch = null;
                    released.Invoke();
                });
            }
            pressed.Invoke();
        });
        return Track(new Disposer(() =>
        {
            shortcut.Dispose();
            watch?.Dispose();
            pressed.Dispose();
            released?.Dispose();
        }));
    }

    // The text reaches the user: as the reason why a shortcut does not work.
    private IDisposable Register(Modifiers modifiers, string name, int key, Action pressed)
    {
        try { return _platform.Keyboard.Register(modifiers, key, pressed); }
        catch (InvalidOperationException e)
        {
            throw new InvalidOperationException(ShortcutRefused(modifiers, name, e.Message));
        }
    }

    internal static string ShortcutRefused(Modifiers modifiers, string key, string why) =>
        ShortcutRefused(KeyNames.Text(modifiers, key), why);

    internal static string ShortcutRefused(string shortcut, string why) => $"{shortcut} cannot be used: {why}";

    // --- key presses for the app in front -------------------------------------------------
    // They are asked for by a shortcut the user is still holding. With Ctrl or Win down every
    // character would be a shortcut of that app, and Ctrl+V with Shift down is this feature's
    // own. So they wait until no other modifier is down, and are dropped rather than sent to a
    // window the user has switched to meanwhile. A long text goes in parts, one per poll, and
    // the same is looked at before each.

    private sealed class PendingKeys(string what, string instead, Modifiers modifiers, long window, long? clipboardVersion, IEnumerable<Action> parts)
    {
        public string What => what;
        public string Instead => instead;
        public Modifiers Modifiers => modifiers;
        public long Window => window;
        public long? ClipboardVersion => clipboardVersion;
        public readonly Queue<Action> Parts = new(parts);
        public bool Started;
        public int Polls;
    }

    private static IEnumerable<string> TextParts(string text)
    {
        for (int from = 0, to; from < text.Length; from = to)
        {
            to = Math.Min(from + TextPart, text.Length);
            // Two that belong together: an emoji, a Windows line break.
            if (to < text.Length && (char.IsHighSurrogate(text[to - 1]) || text[to - 1] == '\r')) to--;
            yield return text[from..to];
        }
    }

    private readonly Queue<PendingKeys> _pendingKeys = new();
    private long _pendingTimer;

    private void SendKeys(string what, string instead, Modifiers modifiers, IEnumerable<Action> parts,
        long? window = null, long? clipboardVersion = null)
    {
        _pendingKeys.Enqueue(new PendingKeys(what, instead, modifiers, window ?? _platform.FocusedWindow(), clipboardVersion, parts));
        SendPendingKeys();
        if (_pendingKeys.Count > 0 && _pendingTimer == 0) _pendingTimer = Track(_scheduler.Every(KeyPollSeconds, SendPendingKeys));
    }

    private void SendPendingKeys()
    {
        while (_pendingKeys.TryPeek(out var next))
        {
            bool held = (_platform.Keyboard.Held() & ~next.Modifiers) != 0;
            if (held && ++next.Polls < MaxKeyPolls) return;
            if (!Refused(next, held) && next.Parts.TryDequeue(out var send))
            {
                send();
                (next.Started, next.Polls) = (true, 0);
                if (next.Parts.Count > 0) return;
            }
            _pendingKeys.Dequeue();
        }
        if (_resources.Remove(_pendingTimer, out var timer)) timer.Dispose();
        _pendingTimer = 0;
    }

    // Why they are not sent, if so; the user is told unless they switched windows themselves.
    private bool Refused(PendingKeys next, bool held)
    {
        var app = _platform.FrontmostApp();
        if (held)
        {
            _log.Log($"keyboard: {next.What} dropped: a modifier key stayed down");
            _panels.Alert(next.Started ? "Typing stopped: a Ctrl, Alt, Shift or Win key was held down."
                : "Nothing was typed: let go of the shortcut keys sooner.");
            return true;
        }
        if (app == null || next.Window == 0 || _platform.FocusedWindow() != next.Window)
        {
            _log.Log($"keyboard: {next.What} dropped: the window it was for is not in front any more");
            return true;
        }
        if (next.ClipboardVersion is long expected && _platform.Clipboard.Version != expected)
        {
            _log.Log($"keyboard: {next.What} dropped: clipboard changed while waiting");
            return true;
        }
        if (_platform.Keyboard.CanReach(next.Window)) return false;
        _log.Log($"keyboard: {next.What} dropped: {app.Name} runs as administrator");
        _panels.Alert($"{app.Name} runs as administrator, and Windows does not let Hammerdeck type there. {next.Instead}".TrimEnd());
        return true;
    }

    // --- random numbers -------------------------------------------------------------------

    private static ulong RandomBits() => BitConverter.ToUInt64(RandomNumberGenerator.GetBytes(8));

    /// <summary>A number in [min, max], each as likely as the others.</summary>
    internal static long RandomInt(long min, long max, Func<ulong> bits)
    {
        if (min > max) throw new ArgumentException("min must not be above max");
        ulong count = unchecked((ulong)max - (ulong)min + 1);   // 0: every 64-bit number
        ulong r = bits();
        if (count != 0)
        {
            // Draws above the last whole multiple of count would favour the low numbers.
            ulong limit = ulong.MaxValue - ulong.MaxValue % count;
            while (r >= limit) r = bits();
            r %= count;
        }
        return unchecked((long)((ulong)min + r));
    }
}
