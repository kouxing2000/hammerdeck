using System.Text.RegularExpressions;

namespace HammerdeckWin.Platform;

/// <summary>Modifier keys as Windows has them; the values are the ones RegisterHotKey takes.</summary>
[Flags]
public enum Modifiers { None = 0, Alt = 1, Ctrl = 2, Shift = 4, Win = 8 }

/// <summary>
/// The shared Lua spells shortcuts for a Mac keyboard: { "cmd", "shift" } and "v", or ⇧⌘V in
/// text. This is the one place that turns either into Windows keys.
/// </summary>
/// <remarks>
/// cmd is Ctrl, as in ⌘V / Ctrl+V. In a combination that has ctrl as well, cmd is Shift
/// instead, so ⌃⌥⌘ stays a set of three: Ctrl+Alt+Shift. Not the Win key: input methods act on
/// Ctrl+Win alone (WeChat Input does), and Windows has most of its own shortcuts there.
/// </remarks>
internal static partial class KeyNames
{
    /// <summary>⌃⌥⌘, the set most of the shared shortcuts use.</summary>
    public const Modifiers Hyper = Modifiers.Ctrl | Modifiers.Alt | Modifiers.Shift;

    private static readonly Dictionary<string, char> Glyphs = new(StringComparer.OrdinalIgnoreCase)
    {
        ["cmd"] = '⌘', ["command"] = '⌘', ["alt"] = '⌥', ["option"] = '⌥',
        ["ctrl"] = '⌃', ["control"] = '⌃', ["shift"] = '⇧',
    };

    // The names HotkeyCenter.swift knows, less the three keypad keys a PC does not have on
    // their own (enter, equals, clear). Punctuation is where a US keyboard has it, as there.
    private static readonly Dictionary<string, int> VirtualKeys = MakeVirtualKeys();

    private static Dictionary<string, int> MakeVirtualKeys()
    {
        var keys = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase)
        {
            ["="] = 0xBB, ["-"] = 0xBD, ["]"] = 0xDD, ["["] = 0xDB, ["'"] = 0xDE, [";"] = 0xBA,
            ["\\"] = 0xDC, [","] = 0xBC, ["/"] = 0xBF, ["."] = 0xBE, ["`"] = 0xC0,
            ["return"] = 0x0D, ["enter"] = 0x0D, ["tab"] = 0x09, ["space"] = 0x20,
            ["delete"] = 0x08, ["backspace"] = 0x08, ["forwarddelete"] = 0x2E, ["escape"] = 0x1B, ["esc"] = 0x1B,
            ["left"] = 0x25, ["up"] = 0x26, ["right"] = 0x27, ["down"] = 0x28,
            ["home"] = 0x24, ["end"] = 0x23, ["pageup"] = 0x21, ["pagedown"] = 0x22, ["help"] = 0x2F,
            ["keypaddecimal"] = 0x6E, ["keypadplus"] = 0x6B, ["keypadminus"] = 0x6D,
            ["keypadmultiply"] = 0x6A, ["keypaddivide"] = 0x6F,
        };
        for (char c = 'a'; c <= 'z'; c++) keys[c.ToString()] = char.ToUpperInvariant(c);
        for (int i = 0; i <= 9; i++) (keys[$"{i}"], keys[$"keypad{i}"]) = ('0' + i, 0x60 + i);
        for (int i = 1; i <= 20; i++) keys[$"f{i}"] = 0x6F + i;
        return keys;
    }

    private static readonly Dictionary<string, string> Shown = new(StringComparer.OrdinalIgnoreCase)
    {
        ["return"] = "Enter", ["delete"] = "Backspace", ["forwarddelete"] = "Delete", ["escape"] = "Esc",
        ["pageup"] = "Page Up", ["pagedown"] = "Page Down",
        ["⇥"] = "Tab", ["↩"] = "Enter", ["␣"] = "Space", ["⌫"] = "Backspace", ["⎋"] = "Esc",
        ["←"] = "Left", ["→"] = "Right", ["↑"] = "Up", ["↓"] = "Down",
    };

    /// <summary>Every modifier name the shared Lua may use, sorted.</summary>
    public static IReadOnlyList<string> ModifierNames { get; } = Glyphs.Keys.Order(StringComparer.Ordinal).ToList();

    /// <exception cref="ArgumentException">An unknown name. Dropping it would leave a shorter
    /// combination, which is some other shortcut.</exception>
    public static Modifiers ParseModifiers(IEnumerable<string> names) => FromGlyphs(names.Select(n =>
        Glyphs.TryGetValue(n, out var glyph) ? glyph : throw new ArgumentException($"unknown modifier '{n}'")).ToHashSet());

    private static Modifiers FromGlyphs(IReadOnlySet<char> glyphs)
    {
        bool cmd = glyphs.Contains('⌘'), ctrl = glyphs.Contains('⌃');
        return (cmd || ctrl ? Modifiers.Ctrl : 0) | (cmd && ctrl || glyphs.Contains('⇧') ? Modifiers.Shift : 0)
            | (glyphs.Contains('⌥') ? Modifiers.Alt : 0);
    }

    /// <exception cref="ArgumentException">Windows has no such key.</exception>
    public static int ParseKey(string name) => VirtualKeys.TryGetValue(name, out var vk)
        ? vk : throw new ArgumentException($"unknown key '{name}'");

    // The other way round. Of two names for one key ("return", "enter") the first is the usual one.
    private static readonly Dictionary<int, string> KeyNamesByCode =
        VirtualKeys.GroupBy(k => k.Value, k => k.Key).ToDictionary(g => g.Key, g => g.First());

    /// <summary>What the shared Lua calls a key; null when it has no name for it.</summary>
    public static string? KeyName(int key) => KeyNamesByCode.GetValueOrDefault(key);

    /// <summary>What the shared Lua calls these modifiers, so that <see cref="ParseModifiers"/>
    /// gives them back. All three are ⌃⌥⌘, as its own shortcuts have them.</summary>
    public static IReadOnlyList<string> LuaModifiers(Modifiers modifiers)
    {
        if (modifiers == Hyper) return ["cmd", "alt", "ctrl"];
        var names = new List<string>();
        if (modifiers.HasFlag(Modifiers.Ctrl)) names.Add("cmd");
        if (modifiers.HasFlag(Modifiers.Alt)) names.Add("alt");
        if (modifiers.HasFlag(Modifiers.Shift)) names.Add("shift");
        return names;
    }

    /// <summary>Why the user cannot have this as a shortcut, whoever uses it now; null when they
    /// can. A shortcut works in every program, so the keys people type with need Ctrl or Alt.</summary>
    public static string? WhyNoShortcut(Modifiers modifiers, int key) =>
        modifiers.HasFlag(Modifiers.Win) ? "The Windows key cannot be part of a shortcut here."
        : KeyName(key) is not string name ? "Hammerdeck has no name for that key. Choose another one."
        : (modifiers & (Modifiers.Ctrl | Modifiers.Alt)) == 0 && key is < 0x70 or > 0x87
            ? $"{Text(modifiers, name)} alone would stop working everywhere else. Add Ctrl or Alt."
        : null;

    /// <summary>"Ctrl+Alt+Shift+D"; the modifiers alone when <paramref name="key"/> is null.</summary>
    public static string Text(Modifiers modifiers, string? key)
    {
        var parts = new[] { Modifiers.Win, Modifiers.Ctrl, Modifiers.Alt, Modifiers.Shift }
            .Where(m => modifiers.HasFlag(m)).Select(m => m.ToString());
        return string.Join("+", key == null ? parts : parts.Append(KeyText(key)));
    }

    /// <summary>One key, as a PC keyboard names it.</summary>
    public static string KeyText(string key) => Shown.TryGetValue(key, out var shown) ? shown
        : key.Length == 0 ? "" : char.ToUpperInvariant(key[0]) + key[1..];

    // Modifier glyphs, then the key they go with if one follows. Of the punctuation keys only
    // those that do not also end a clause or join words ("hold ⌥, then", "⌥-click").
    [GeneratedRegex(@"([⌃⌥⇧⌘]+)([A-Za-z][A-Za-z0-9]*|[0-9]|[=\[\]\\/;`⇥↩␣⌫⎋←→↑↓])?")]
    private static partial Regex Combination();

    [GeneratedRegex("[⇥↩␣⌫⎋]")]
    private static partial Regex LoneKey();

    /// <summary>Text for the user, with Mac key glyphs written the Windows way: "⇧⌘V" becomes
    /// "Ctrl+Shift+V". Covers copy with glyphs in it as well as names built at run time.</summary>
    public static string ForWindows(string text) => LoneKey().Replace(
        Combination().Replace(text, m => Text(FromGlyphs(m.Groups[1].Value.ToHashSet()),
            m.Groups[2].Success ? m.Groups[2].Value : null)),
        m => KeyText(m.Value));
}
