using System.Text.RegularExpressions;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

/// <summary>
/// The real password_generator, insert_datetime and plain_paste Lua, booted by
/// windows/lua/boot.lua over fakes and driven by their shortcuts.
/// </summary>
public sealed class TextFeatureTests : IDisposable
{
    private const Modifiers Hyper = Modifiers.Ctrl | Modifiers.Alt | Modifiers.Shift;
    private const Modifiers CtrlShift = Modifiers.Ctrl | Modifiers.Shift;
    private const double Settle = 0.5, Poll = 0.02;

    private readonly FakePlatform _platform;
    private readonly ManualScheduler _scheduler = new();
    private readonly MemorySettings _settings = new();
    private readonly ListLog _log = new();
    private readonly FakePanels _panels = new();
    private readonly HostRuntime _rt;

    public TextFeatureTests()
    {
        _platform = new FakePlatform(Directory.CreateTempSubdirectory("hd-home-").FullName);
        _platform.Activate("Editor", "a.txt");
        _rt = new HostRuntime(_platform, _scheduler, _settings, _log, new FakeWidgets(), _panels, new FakeHttp());
        _rt.Lua.Eval("""
            local real = os.time
            __clock = real{ year = 2026, month = 12, day = 16, hour = 15, min = 4, sec = 5 }
            os.time = function(t) if t then return real(t) end return __clock end
            """);
        Assert.True(_rt.Boot(Repo.BootFile, Repo.AppDir), string.Join("\n", _log.Lines));
    }

    public void Dispose()
    {
        _rt.Dispose();
        Assert.Equal(0, _scheduler.TimerCount);
        Assert.Empty(Keyboard.Shortcuts);
        Assert.DoesNotContain(_log.Lines, l => l.Contains("is not implemented by the Windows host") || l.Contains("failed"));
    }

    private FakeKeyboard Keyboard => _platform.Keyboard;
    private FakeClipboard Clipboard => _platform.Clipboard;
    private void Option(string feature, string key, object value) => _settings.Set($"hammerdeck.opt.{feature}.{key}", value);
    private void Trigger(string action, string trigger) => _settings.Set("hammerdeck.trigger." + action, trigger);
    private FeatureRow Row(string id) => _rt.Features().Single(f => f.Id == id);

    // --- password_generator -----------------------------------------------------------

    [Fact]
    public void A_password_goes_to_the_clipboard_as_a_secret()
    {
        _rt.SetEnabled("password_generator", true);
        Keyboard.Hit(Hyper, 'P');
        var first = Clipboard.Text!;
        Assert.Equal(20, first.Length);
        Assert.True(Clipboard.Secret);
        foreach (var kind in new[] { "[a-z]", "[A-Z]", "[2-9]", "[^A-Za-z0-9]" }) Assert.Matches(kind, first);
        Assert.DoesNotMatch("[0O1lI]", first);
        Assert.Contains("20", Assert.Single(_panels.Notes).Text);

        Keyboard.Hit(Hyper, 'P');
        Assert.NotEqual(first, Clipboard.Text);
        Assert.DoesNotContain(_log.Lines, l => l.Contains(first) || l.Contains(Clipboard.Text!));
    }

    [Fact]
    public void A_password_follows_its_options()
    {
        Option("password_generator", "length", 32L);
        foreach (var kind in new[] { "lowercase", "uppercase", "symbols" }) Option("password_generator", kind, false);
        _rt.SetEnabled("password_generator", true);
        Keyboard.Hit(Hyper, 'P');
        Assert.Matches("^[2-9]{32}$", Clipboard.Text!);
    }

    [Fact]
    public void A_busy_clipboard_is_not_reported_as_a_copied_password()
    {
        _rt.SetEnabled("password_generator", true);
        Clipboard.Busy = true;
        Keyboard.Hit(Hyper, 'P');
        Assert.Empty(_panels.Notes);
        Assert.Equal("The clipboard cannot be used right now: another program is using it.", Assert.Single(_panels.Alerts));
        _log.Lines.Clear();   // this one did fail
    }

    [Theory]
    [InlineData(1L)]
    [InlineData(129L)]
    [InlineData(20.5)]
    public void An_invalid_password_length_prevents_the_feature_from_starting(object length)
    {
        const string feature = "password_generator";
        Option(feature, "length", length);
        _rt.SetEnabled(feature, true);

        Assert.NotNull(Row(feature).Error);
        Assert.Empty(Keyboard.Shortcuts);
        _log.Lines.Clear();   // this one did fail
    }

    // --- insert_datetime --------------------------------------------------------------

    [Theory]
    [InlineData(null, "12/16/2026 03:04:05 PM")]
    [InlineData("%Y-%m-%d %H:%M:%S", "2026-12-16 15:04:05")]
    [InlineData("%A, %B %d, %Y", "Wednesday, December 16, 2026")]
    public void The_date_is_typed_once_the_shortcut_is_let_go(string? format, string typed)
    {
        if (format != null) Option("insert_datetime", "format", format);
        _rt.SetEnabled("insert_datetime", true);
        Keyboard.ModifiersDown = Hyper;
        Keyboard.Hit(Hyper, 'D');
        _scheduler.FireEvery(Poll);
        Keyboard.ModifiersDown = Modifiers.Shift;
        _scheduler.FireEvery(Poll);
        Assert.Empty(Keyboard.Sent);
        Keyboard.ModifiersDown = Modifiers.None;
        _scheduler.FireEvery(Poll);
        _scheduler.FireEvery(Poll);
        Assert.Equal(["type " + typed], Keyboard.Sent);
    }

    [Fact]
    public void Nothing_is_typed_into_a_window_the_user_switched_to()
    {
        _rt.SetEnabled("insert_datetime", true);
        Keyboard.ModifiersDown = Hyper;
        Keyboard.Hit(Hyper, 'D');
        _platform.Window = 42;
        Keyboard.ModifiersDown = Modifiers.None;
        _scheduler.FireEvery(Poll);
        Assert.Empty(Keyboard.Sent);
        Assert.Contains(_log.Lines, l => l.Contains("not in front any more"));
    }

    [Fact]
    public void Keys_held_for_too_long_are_reported_and_type_nothing_later()
    {
        _rt.SetEnabled("insert_datetime", true);
        Keyboard.ModifiersDown = Hyper;
        Keyboard.Hit(Hyper, 'D');
        for (int i = 0; i < 200; i++) _scheduler.FireEvery(Poll);
        Assert.Single(_panels.Alerts);
        Keyboard.ModifiersDown = Modifiers.None;
        _scheduler.FireEvery(Poll);
        Assert.Empty(Keyboard.Sent);
    }

    [Fact]
    public void An_app_that_runs_as_administrator_is_reported()
    {
        Keyboard.InReach = false;
        _rt.SetEnabled("insert_datetime", true);
        Keyboard.Hit(Hyper, 'D');
        Assert.Empty(Keyboard.Sent);
        Assert.Contains("Editor runs as administrator", Assert.Single(_panels.Alerts));
    }

    // --- plain_paste ------------------------------------------------------------------

    [Fact]
    public void Plain_paste_cleans_the_clipboard_and_presses_ctrl_v()
    {
        Clipboard.WriteText("  some text\r\n", secret: false);
        _rt.SetEnabled("plain_paste", true);
        Keyboard.ModifiersDown = CtrlShift;
        Keyboard.Hit(CtrlShift, 'V');
        Assert.Equal("some text", Clipboard.Text);
        Assert.False(Clipboard.Secret);

        // Shift still down would make it this very shortcut again; Ctrl is part of Ctrl+V.
        _scheduler.FireAfter(Settle);
        _scheduler.FireEvery(Poll);
        Assert.Empty(Keyboard.Sent);
        Keyboard.ModifiersDown = Modifiers.Ctrl;
        _scheduler.FireEvery(Poll);
        Assert.Equal(["press Ctrl+V"], Keyboard.Sent);
    }

    [Fact]
    public void A_copied_secret_stays_one()
    {
        Clipboard.WriteText(" hunter2 ", secret: true);
        _rt.SetEnabled("plain_paste", true);
        Keyboard.Hit(CtrlShift, 'V');
        Assert.Equal("hunter2", Clipboard.Text);
        Assert.True(Clipboard.Secret);
        Assert.DoesNotContain(_log.Lines, l => l.Contains("hunter2"));
        _scheduler.FireAfter(Settle);
    }

    [Theory]
    [InlineData("window")]
    [InlineData("clipboard")]
    public void A_paste_is_dropped_when_its_target_or_the_text_changed(string changed)
    {
        Clipboard.WriteText("text", secret: false);
        _rt.SetEnabled("plain_paste", true);
        Keyboard.Hit(CtrlShift, 'V');
        if (changed == "window") _platform.Window = 42;
        else Clipboard.WriteText("other", secret: false);
        _scheduler.FireAfter(Settle);
        Assert.Empty(Keyboard.Sent);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void A_clipboard_change_while_waiting_for_modifiers_cancels_input(bool type)
    {
        Clipboard.WriteText("  text  ", secret: false);
        _rt.SetEnabled("plain_paste", true);
        Keyboard.ModifiersDown = CtrlShift;
        if (type) Keyboard.Hit(Hyper, 'Y');
        else
        {
            Keyboard.Hit(CtrlShift, 'V');
            _scheduler.FireAfter(Settle);
            Assert.Equal("text", Clipboard.Text);
        }
        Assert.Empty(Keyboard.Sent);

        Clipboard.WriteText("replacement", secret: true);
        Keyboard.ModifiersDown = Modifiers.None;
        _scheduler.FireEvery(Poll);

        Assert.Empty(Keyboard.Sent);
    }

    [Fact]
    public void The_clipboard_can_be_typed_instead()
    {
        Option("plain_paste", "mode", "newlinesToCommas");
        Clipboard.WriteText(" a\r\nb ", secret: false);
        _rt.SetEnabled("plain_paste", true);
        Keyboard.Hit(Hyper, 'Y');
        Assert.Equal(["type a,b"], Keyboard.Sent);
        Assert.Equal(" a\r\nb ", Clipboard.Text);
    }

    private static readonly string LongText = string.Concat(Enumerable.Range(0, 1500).Select(i => i % 7 == 0 ? "\r\n" : "a\uD83D\uDE00"));

    [Fact]
    public void A_long_text_is_typed_in_parts()
    {
        Clipboard.WriteText("x" + LongText + "x", secret: false);
        _rt.SetEnabled("plain_paste", true);
        Keyboard.Hit(Hyper, 'Y');
        Assert.Single(Keyboard.Sent);   // Windows drops what is more than it takes at a time
        for (int i = 0; i < 50; i++) _scheduler.FireEvery(Poll);
        var parts = Keyboard.Sent.Select(s => s["type ".Length..]).ToList();
        Assert.Equal("x" + LongText + "x", string.Concat(parts));
        Assert.All(parts, p => Assert.InRange(p.Length, 1, 200));
        Assert.DoesNotContain(parts, p => char.IsLowSurrogate(p[0]) || p[0] == '\n');
    }

    [Fact]
    public void Typing_stops_when_the_user_switches_windows_or_holds_a_key()
    {
        Clipboard.WriteText("x" + LongText + "x", secret: false);
        _rt.SetEnabled("plain_paste", true);
        Keyboard.Hit(Hyper, 'Y');
        _platform.Window = 42;
        for (int i = 0; i < 50; i++) _scheduler.FireEvery(Poll);
        Assert.Single(Keyboard.Sent);

        Keyboard.Hit(Hyper, 'Y');
        Keyboard.ModifiersDown = Modifiers.Ctrl;
        for (int i = 0; i < 200; i++) _scheduler.FireEvery(Poll);
        Assert.Equal(2, Keyboard.Sent.Count);
        Assert.StartsWith("Typing stopped", Assert.Single(_panels.Alerts));
    }

    // Pressing Ctrl+V would run the action again, and that one would press it again.
    [Fact]
    public void Plain_paste_on_ctrl_v_itself_does_not_run_in_circles()
    {
        Trigger("plain_paste.main", "hotkey|cmd|v");
        Clipboard.WriteText("text", secret: false);
        _rt.SetEnabled("plain_paste", true);
        Keyboard.Hit(Modifiers.Ctrl, 'V');
        _scheduler.FireAfter(Settle);
        Assert.Empty(Keyboard.Sent);
        Assert.StartsWith("Ctrl+V is a shortcut of Hammerdeck itself", Assert.Single(_panels.Alerts));
    }

    [Fact]
    public void An_empty_clipboard_is_reported()
    {
        _rt.SetEnabled("plain_paste", true);
        Keyboard.Hit(CtrlShift, 'V');
        Assert.Single(_panels.Alerts);
        Assert.Null(Clipboard.Text);
    }

    // --- the shortcuts themselves -----------------------------------------------------

    [Fact]
    public void Switching_a_feature_off_gives_its_shortcuts_back()
    {
        _rt.SetEnabled("plain_paste", true);
        Assert.Equal(2, Keyboard.Shortcuts.Count);
        Assert.Equal([("Ctrl+Shift+V"), ("Ctrl+Alt+Shift+Y")], Row("plain_paste").Shortcuts.Select(s => s.Keys));
        _rt.SetEnabled("plain_paste", false);
        Assert.Empty(Keyboard.Shortcuts);
    }

    [Fact]
    public void A_shortcut_another_program_holds_is_reported()
    {
        Keyboard.TakenByOthers.Add((CtrlShift, 'V'));
        _rt.SetEnabled("plain_paste", true);
        var row = Row("plain_paste");
        Assert.Null(row.Error);
        Assert.Equal("Paste as Plain Text (a shortcut is not working)", row.Title);
        Assert.Equal(["Paste as Plain Text: Ctrl+Shift+V cannot be used: another program already uses it."], row.Problems);
        Assert.StartsWith("Ctrl+Shift+V cannot be used: another program already uses it.\n", row.ToolTip);
        Assert.Equal([(Hyper, 'Y')], Keyboard.Shortcuts.Keys);   // its other shortcut works

        Trigger("plain_paste.main", "hotkey|cmd,ctrl|b");   // the user picks another one
        _rt.SetEnabled("plain_paste", false);
        _rt.SetEnabled("plain_paste", true);
        Assert.Empty(Row("plain_paste").Problems);
        Assert.Equal("Paste as Plain Text", Row("plain_paste").Title);
        Assert.Contains((CtrlShift, 'B'), Keyboard.Shortcuts.Keys);
    }

    [Fact]
    public void Every_shortcut_that_does_not_work_is_named()
    {
        Keyboard.TakenByOthers.Add((CtrlShift, 'V'));
        Trigger("password_generator.main", "hotkey|cmd,ctrl,alt|y");
        _rt.SetEnabled("password_generator", true);
        _rt.SetEnabled("plain_paste", true);
        var row = Row("plain_paste");
        string[] refused = ["Ctrl+Shift+V cannot be used: another program already uses it.",
            "Ctrl+Alt+Shift+Y cannot be used: Hammerdeck already uses it."];
        Assert.Equal(refused.Select(why => "Paste as Plain Text: " + why), row.Problems);
        Assert.StartsWith(string.Join("\n", refused) + "\n", row.ToolTip);
    }

    [Fact]
    public void A_shortcut_two_features_want_is_reported_and_handed_on()
    {
        Trigger("insert_datetime.main", "hotkey|cmd,ctrl,alt|p");
        _rt.SetEnabled("password_generator", true);
        _rt.SetEnabled("insert_datetime", true);
        Assert.Empty(Row("password_generator").Problems);
        Assert.Equal(["Ctrl+Alt+Shift+P cannot be used: Hammerdeck already uses it"], Row("insert_datetime").Unusable);

        _rt.SetEnabled("password_generator", false);
        Assert.Empty(Row("insert_datetime").Problems);
        Keyboard.Hit(Hyper, 'P');
        Assert.Equal(["type 12/16/2026 03:04:05 PM"], Keyboard.Sent);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void A_shortcut_stays_with_its_feature_across_a_restart(bool firstRun)
    {
        _rt.SetEnabled("password_generator", true);
        _rt.StopAll();
        Trigger("insert_datetime.main", "hotkey|cmd,ctrl,alt|p");   // edited while it was not running
        _settings.Set("hammerdeck.enabled.insert_datetime", true);
        if (firstRun) _settings.Values.Remove("hammerdeck.enabled.usage_stats");

        using var again = new HostRuntime(_platform, _scheduler, _settings, _log, new FakeWidgets(), _panels, new FakeHttp());
        Assert.True(again.Boot(Repo.BootFile, Repo.AppDir), string.Join("\n", _log.Lines));
        Assert.Equal(["Insert Date/Time (a shortcut is not working)"],
            again.Features().Where(f => f.Problems.Count > 0).Select(f => f.Title));
    }

    [Fact]
    public void A_misspelled_shortcut_is_reported_and_the_list_still_works()
    {
        Trigger("password_generator.main", "hotkey|cmmd,alt|p");
        _rt.SetEnabled("password_generator", true);
        Assert.Equal(["unknown modifier 'cmmd'"], Row("password_generator").Unusable);
        Assert.Empty(Row("password_generator").Shortcuts);
        _log.Lines.Clear();   // this one did fail
    }

    private void TwoChords()
    {
        Trigger("password_generator.main", "chord|cmd,shift|a|p");
        Trigger("insert_datetime.main", "chord|cmd,shift|a|d,t");
        _rt.SetEnabled("password_generator", true);
        _rt.SetEnabled("insert_datetime", true);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void A_conflicting_chord_leaves_the_first_binding_usable(bool shortFirst)
    {
        const string shortChord = "password_generator";
        const string longChord = "insert_datetime";
        Trigger(shortChord + ".main", "chord|cmd,shift|a|d");
        Trigger(longChord + ".main", "chord|cmd,shift|a|d,t");
        var first = shortFirst ? shortChord : longChord;
        var second = shortFirst ? longChord : shortChord;
        _rt.SetEnabled(first, true);
        _rt.SetEnabled(second, true);

        Assert.Empty(Row(first).Problems);
        Assert.Single(Row(second).Unusable);
        _log.Lines.Clear();   // the second binding did fail

        Keyboard.Hit(CtrlShift, 'A');
        Keyboard.Hit(Modifiers.None, 'D');
        if (shortFirst)
        {
            Assert.Equal(20, Clipboard.Text!.Length);
            Assert.Empty(Keyboard.Sent);
        }
        else
        {
            Assert.Empty(Keyboard.Sent);
            Keyboard.Hit(Modifiers.None, 'T');
            Assert.Equal(["type 12/16/2026 03:04:05 PM"], Keyboard.Sent);
            Assert.Null(Clipboard.Text);
        }
    }

    [Theory]
    [InlineData(Modifiers.None)]
    [InlineData(CtrlShift)]   // the first step's modifiers still down
    public void A_chord_fires_after_its_last_key(Modifiers held)
    {
        TwoChords();
        Assert.Equal("Ctrl+Shift+A, D, T", Assert.Single(Row("insert_datetime").Shortcuts).Keys);
        Assert.Equal([(CtrlShift, 'A')], Keyboard.Shortcuts.Keys);

        Keyboard.Hit(CtrlShift, 'A');
        Keyboard.Hit(held, 'D');
        Assert.DoesNotContain((Modifiers.None, 'P'), Keyboard.Shortcuts.Keys);
        Keyboard.Hit(held, 'T');
        Assert.Equal(["type 12/16/2026 03:04:05 PM"], Keyboard.Sent);
        Assert.Null(Clipboard.Text);
        Assert.Equal([(CtrlShift, 'A')], Keyboard.Shortcuts.Keys);

        Keyboard.Hit(CtrlShift, 'A');
        Keyboard.Hit(held, 'P');
        Assert.Equal(20, Clipboard.Text!.Length);
    }

    [Fact]
    public void A_chord_shows_what_can_follow_and_gives_the_keys_back()
    {
        TwoChords();
        Keyboard.Hit(CtrlShift, 'A');
        Assert.Null(_panels.OpenHint);
        _scheduler.FireAfter(0.35);
        Assert.Equal("Ctrl+Shift+A ...", _panels.OpenHint!.Title);
        Assert.Matches(@"^D   \.\.\.\nP   \S", _panels.OpenHint.Text);
        Keyboard.Hit(Modifiers.None, 0x1B);
        Assert.Null(_panels.OpenHint);
        Assert.Single(Keyboard.Shortcuts);

        Keyboard.Hit(CtrlShift, 'A');
        _scheduler.FireAfter(2.1);   // nothing pressed
        Assert.Single(Keyboard.Shortcuts);

        Keyboard.Hit(CtrlShift, 'A');
        _rt.SetEnabled("password_generator", false);
        Assert.Single(Keyboard.Shortcuts);   // the other chord still starts with it
    }

    [Fact]
    public void A_release_callback_comes_once_the_key_is_up()
    {
        _rt.Lua.Eval("""
            __seen = ""
            __id = native.bind_hotkey({ "alt" }, "f5", function() __seen = __seen .. "down " end, function() __seen = __seen .. "up " end)
            """);
        Keyboard.KeysDown.Add(0x74);
        Keyboard.Hit(Modifiers.Alt, 0x74);
        _scheduler.FireEvery(Poll);
        Assert.Equal("down ", _rt.Lua.Eval("return __seen"));
        Keyboard.KeysDown.Clear();
        _scheduler.FireEvery(Poll);
        _scheduler.FireEvery(Poll);
        Assert.Equal("down up ", _rt.Lua.Eval("return __seen"));
        _rt.Lua.Eval("native.stop(__id) native.stop(__id)");
        Assert.Empty(Keyboard.Shortcuts);
    }

    [Fact]
    public void A_refused_shortcut_keeps_nothing_of_the_feature()
    {
        Keyboard.TakenByOthers.Add((Modifiers.Alt, 0x74));
        Assert.Equal(0L, _rt.Lua.Eval("""
            local kept = setmetatable({}, { __mode = "k" })
            for i = 1, 5 do
                local fn = function() return i end
                kept[fn] = true
                assert(not pcall(native.bind_hotkey, { "alt" }, "f5", fn))
                assert(not pcall(native.bind_chord, { "alt" }, "f5", { "b" }, fn))
            end
            collectgarbage()
            local n = 0
            for _ in pairs(kept) do n = n + 1 end
            return n
            """));
    }

    [Fact]
    public void Glyphs_in_a_text_are_written_the_windows_way()
    {
        _rt.Lua.Eval("""native.notify("⌘V", "Release ⌥ to switch") native.alert("用 ⌘V 粘贴")""");
        Assert.Equal(("Ctrl+V", "Release Alt to switch"), Assert.Single(_panels.Notes));
        Assert.Equal("用 Ctrl+V 粘贴", Assert.Single(_panels.Alerts));
        Assert.DoesNotContain(_rt.Features(), f => Regex.IsMatch(f.Name + f.Description, "[⌘⌥⌃⇧]"));
    }
}
