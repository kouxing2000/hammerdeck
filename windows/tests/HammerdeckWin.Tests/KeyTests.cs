using HammerdeckWin.Bridge;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

public class KeyTests
{
    [Theory]
    [InlineData("cmd", "v", "Ctrl+V")]
    [InlineData("shift command", "v", "Ctrl+Shift+V")]
    [InlineData("cmd alt ctrl", "d", "Ctrl+Alt+Shift+D")]
    [InlineData("CTRL cmd", "left", "Ctrl+Shift+Left")]
    [InlineData("control", "delete", "Ctrl+Backspace")]
    [InlineData("option", "f5", "Alt+F5")]
    [InlineData("", "forwarddelete", "Delete")]
    public void Mac_shortcuts_have_a_windows_form(string modifiers, string key, string text)
    {
        var parsed = KeyNames.ParseModifiers(modifiers.Split(' ', StringSplitOptions.RemoveEmptyEntries));
        Assert.Equal(text, KeyNames.Text(parsed, key));
        Assert.True(KeyNames.ParseKey(key) > 0);
    }

    [Theory]
    [InlineData("⇧⌘V — the system's key", "Ctrl+Shift+V — the system's key")]
    [InlineData("hotkey: ⌃⌥⌘F12", "hotkey: Ctrl+Alt+Shift+F12")]
    [InlineData("用⌘V粘贴", "用Ctrl+V粘贴")]
    [InlineData("松开 ⌥ 切换 · ⇧⇥ 后退", "松开 Alt 切换 · Shift+Tab 后退")]
    [InlineData("hold ⌥, or ⌥-click; ⎋ closes", "hold Alt, or Alt-click; Esc closes")]
    [InlineData("a → b", "a → b")]
    public void Glyphs_become_words(string mac, string windows) => Assert.Equal(windows, KeyNames.ForWindows(mac));

    // The list the headless Lua suite is written against.
    [Fact]
    public void The_modifier_names_are_the_ones_the_shared_lua_uses() =>
        Assert.Equal(["alt", "cmd", "command", "control", "ctrl", "option", "shift"], KeyNames.ModifierNames);

    [Fact]
    public void A_text_is_sent_as_characters_with_enter_and_tab_as_keys()
    {
        var input = WindowsKeyboard.TextInput("é\t\r\n😀");
        var down = input.Where(i => (i.ki.dwFlags & Win32.KEYEVENTF_KEYUP) == 0).ToList();
        Assert.Equal(input.Length, 2 * down.Count);
        Assert.Equal([0, 0x09, 0x0D, 0, 0], down.Select(i => (int)i.ki.wVk));
        Assert.Equal("é😀", string.Concat(down.Where(i => i.ki.wVk == 0).Select(i => (char)i.ki.wScan)));
    }

    [Fact]
    public void A_key_press_brings_its_modifiers_and_lets_them_go()
    {
        static string Of(Win32.INPUT i) => $"{((i.ki.dwFlags & Win32.KEYEVENTF_KEYUP) == 0 ? "+" : "-")}{i.ki.wVk:X2}";
        Assert.Equal(["+11", "+56", "-56", "-11"], WindowsKeyboard.PressInput(Modifiers.Ctrl, 'V').Select(Of));
        Assert.Equal(["+5B", "+10", "+25", "-25", "-10", "-5B"], WindowsKeyboard.PressInput(Modifiers.Win | Modifiers.Shift, 0x25).Select(Of));
        Assert.Equal(["+56", "-56"], WindowsKeyboard.PressInput(Modifiers.None, 'V').Select(Of));   // Ctrl is down already
        // SendInput refuses everything when this is another size than Windows has it.
        Assert.Equal(40, System.Runtime.InteropServices.Marshal.SizeOf<Win32.INPUT>());
    }

    [Fact]
    public void Random_numbers_cover_the_range_evenly()
    {
        var seen = Enumerable.Range(0, 20_000).Select(_ => Native.RandomInt(-1, 3, () => (ulong)Random.Shared.NextInt64() * 2)).ToList();
        Assert.Equal([-1L, 0L, 1L, 2L, 3L], seen.Distinct().Order());
        Assert.All(seen.GroupBy(n => n), g => Assert.InRange(g.Count(), 3600, 4400));
        // The last partial run of a range is drawn again, not folded onto its low end.
        var draws = new Queue<ulong>([ulong.MaxValue, 4]);
        Assert.Equal(5, Native.RandomInt(1, 10, draws.Dequeue));
        Assert.Equal(long.MinValue, Native.RandomInt(long.MinValue, long.MaxValue, () => 0));
        Assert.Equal(7, Native.RandomInt(7, 7, () => 123));
        Assert.Throws<ArgumentException>(() => Native.RandomInt(2, 1, () => 0));
    }
}
