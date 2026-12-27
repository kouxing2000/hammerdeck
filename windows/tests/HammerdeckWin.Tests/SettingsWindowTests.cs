using System.Drawing;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Windows.Forms;
using HammerdeckWin.Platform;
using HammerdeckWin.Ui;

namespace HammerdeckWin.Tests;

/// <summary>
/// The Settings window over the real shared Lua, booted by windows/lua/boot.lua. The window is
/// a real one, on a desktop of its own: it can have the focus without taking the user's.
/// </summary>
public sealed class SettingsWindowTests : IDisposable
{
    private const Modifiers Hyper = Modifiers.Ctrl | Modifiers.Alt | Modifiers.Shift;
    private const Modifiers CtrlShift = Modifiers.Ctrl | Modifiers.Shift;

    private readonly FakePlatform _platform;
    private readonly ManualScheduler _scheduler = new();
    private readonly MemorySettings _settings = new();
    private readonly ListLog _log = new();
    private readonly FakePanels _panels = new();
    private readonly FakeWidgets _widgets = new();
    private HostRuntime _rt;

    public SettingsWindowTests()
    {
        _platform = new FakePlatform(Directory.CreateTempSubdirectory("hd-home-").FullName);
        _platform.Activate("Editor", "a.txt");
        _rt = Boot();
    }

    private HostRuntime Boot()
    {
        var rt = new HostRuntime(_platform, _scheduler, _settings, _log, _widgets, _panels, new FakeHttp());
        Assert.True(rt.Boot(Repo.BootFile, Repo.AppDir), string.Join("\n", _log.Lines));
        return rt;
    }

    public void Dispose()
    {
        _rt.Dispose();
        Assert.Equal(0, _scheduler.TimerCount);
        Assert.Empty(Keyboard.Shortcuts);
        Assert.DoesNotContain(_log.Lines, l => l.Contains("is not implemented by the Windows host"));
    }

    private FakeKeyboard Keyboard => _platform.Keyboard;
    private FeatureRow Row(string id) => _rt.Features().Single(f => f.Id == id);
    private OptionRow Option(string id, string key) => Row(id).Options.Single(o => o.Key == key);
    private ActionRow Action(string id, string action = "main") => Row(id).Actions.Single(a => a.Id == action);
    private object? Stored(string id, string key) => _settings.Get($"hammerdeck.opt.{id}.{key}");

    // --- options, without the window ------------------------------------------------------

    [Fact]
    public void The_readme_lists_every_option()
    {
        var readme = File.ReadAllText(Repo.Root + "/windows/README.md");
        foreach (var f in _rt.Features())
        {
            var line = Regex.Match(readme, $@"^\| `{f.Id}` \|.*?\|(.*)\|\s*$", RegexOptions.Multiline).Groups[1].Value;
            foreach (var o in f.Options) Assert.Contains($"`{o.Key}`", line);
        }
    }

    [Fact]
    public void Options_come_with_what_an_editor_needs()
    {
        var length = Option("password_generator", "length");
        Assert.Equal(("int", 20L, 8L, 128L, false, null), (length.Type, length.Value, length.Min, length.Max, length.Changed, length.Problem));
        Assert.Equal([("plainText", "Plain text"), ("newlinesToCommas", "Newlines to commas")],
            Option("plain_paste", "mode").Choices.Select(c => ((string)c.Value!, c.Label)));
        Assert.Equal("Preview", Option("insert_datetime", "customFormat").Button);
        Assert.DoesNotContain(Row("usage_stats").Options, o => o.Key.StartsWith("track"));   // they do nothing here
        Assert.DoesNotContain("estart", Option("usage_stats", "dir").Label + Option("usage_stats", "dir").Hint);
    }

    [Theory]
    [InlineData("break_reminder", "workMin", 91L, "Enter a whole number from 5 to 90.")]
    [InlineData("break_reminder", "workMin", "", "Enter a whole number from 5 to 90.")]
    [InlineData("sleep_schedule", "sleepAt", "24:00", "Enter a time from 00:00 to 23:59, like 08:30.")]
    [InlineData("insert_datetime", "customFormat", "%Q", "Invalid format -- invalid conversion specifier '%Q'")]
    public void A_value_the_feature_would_refuse_is_refused(string id, string key, object value, string why)
    {
        Assert.Equal(why, _rt.SetOption(id, key, value));
        Assert.Null(Stored(id, key));
    }

    [Fact]
    public void A_folder_is_used_at_once()
    {
        var dir = _platform.HomeDir + "/elsewhere";
        Assert.Null(_rt.SetOption("usage_stats", "dir", dir));
        _rt.Lua.Eval("local now = os.time; os.time = function(t) return t and now(t) or now() + 60 end");
        _platform.Activate("Other");
        _rt.StopAll();
        Assert.NotEmpty(Directory.GetFiles(dir, "*.csv", SearchOption.AllDirectories));
    }

    [Fact]
    public void A_feature_that_failed_over_a_value_starts_with_a_better_one()
    {
        _settings.Set("hammerdeck.opt.password_generator.length", 500L);
        _rt.SetEnabled("password_generator", true);
        Assert.Equal("Length: Enter a whole number from 8 to 128.", Row("password_generator").Reason);
        Assert.Equal("Enter a whole number from 8 to 128.", Option("password_generator", "length").Problem);
        Assert.Empty(Keyboard.Shortcuts);
        Assert.Null(_rt.SetOption("password_generator", "length", 12L));
        Assert.Null(Row("password_generator").Error);
        Keyboard.Hit(Hyper, 'P');
        Assert.Equal(12, _platform.Clipboard.Text!.Length);
    }

    // --- shortcuts, without the window ----------------------------------------------------

    [Fact]
    public void A_new_shortcut_works_at_once_and_can_be_reset()
    {
        _rt.SetEnabled("plain_paste", true);
        Assert.Null(_rt.SetShortcut("plain_paste", "main", new Shortcut(Modifiers.Ctrl | Modifiers.Alt, 'B'), take: false));
        Assert.Equal([(Modifiers.Ctrl | Modifiers.Alt, 'B'), (Hyper, 'Y')], Keyboard.Shortcuts.Keys.Order());
        Assert.Equal(("Ctrl+Alt+B", true), (Action("plain_paste").Keys, Action("plain_paste").Changed));
        Assert.Equal("hotkey|alt,cmd|b", _settings.Get("hammerdeck.trigger.plain_paste.main"));
        Assert.Null(_rt.SetShortcut("plain_paste", "main", null, take: false));
        Assert.Equal(("Ctrl+Shift+V", false), (Action("plain_paste").Keys, Action("plain_paste").Changed));
        Assert.Contains((CtrlShift, 'V'), Keyboard.Shortcuts.Keys);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]   // it registers nothing then, and still has to notice
    public void Keys_of_another_program_are_refused_and_the_old_ones_stay(bool on)
    {
        if (on) _rt.SetEnabled("insert_datetime", true);
        Keyboard.TakenByOthers.Add((Modifiers.Alt, 'D'));
        Assert.Equal("Alt+D cannot be used: another program already uses it",
            _rt.SetShortcut("insert_datetime", "main", new Shortcut(Modifiers.Alt, 'D'), take: false));
        Assert.Equal("Ctrl+Alt+Shift+D", Action("insert_datetime").Keys);
        Assert.Equal(on, Keyboard.IsOurs(Hyper, 'D'));
    }

    [Fact]
    public void Reset_checks_the_default_even_when_the_feature_is_off()
    {
        Assert.False(Row("insert_datetime").Enabled);
        Assert.Null(_rt.SetShortcut("insert_datetime", "main", new Shortcut(Modifiers.Alt, 'J'), take: false));
        Keyboard.TakenByOthers.Add((Hyper, 'D'));
        Assert.Equal("Ctrl+Alt+Shift+D cannot be used: another program already uses it",
            _rt.SetShortcut("insert_datetime", "main", null, take: false));
        Assert.Equal("Alt+J", Action("insert_datetime").Keys);
    }

    [Fact]
    public void A_feature_that_failed_to_start_still_checks_new_keys()
    {
        _settings.Set("hammerdeck.opt.password_generator.length", 500L);
        _rt.SetEnabled("password_generator", true);
        Assert.True(Row("password_generator").Enabled);
        Assert.NotNull(Row("password_generator").Error);
        Keyboard.TakenByOthers.Add((Modifiers.Alt, 'D'));
        Assert.Equal("Alt+D cannot be used: another program already uses it",
            _rt.SetShortcut("password_generator", "main", new Shortcut(Modifiers.Alt, 'D'), take: false));
        Assert.Equal("Ctrl+Alt+Shift+P", Action("password_generator").Keys);
    }

    [Fact]
    public void Keys_of_another_feature_are_given_only_when_asked_for()
    {
        _rt.SetEnabled("insert_datetime", true);
        _rt.SetEnabled("password_generator", true);
        var p = new Shortcut(Hyper, 'P');
        Assert.Null(_rt.Holder("insert_datetime", "main", new Shortcut(Hyper, 'X')));
        Assert.Equal("Password Generator has Ctrl+Alt+Shift+P.", _rt.Holder("insert_datetime", "main", p));
        _rt.SetShortcut("password_generator", "main", new Shortcut(Modifiers.Alt, 0xBC), take: false);
        Assert.Equal("Password Generator has Alt+,.", _rt.Holder("insert_datetime", "main", new Shortcut(Modifiers.Alt, 0xBC)));
        _rt.SetShortcut("password_generator", "main", null, take: false);
        Assert.NotNull(_rt.SetShortcut("insert_datetime", "main", p, take: false));
        Assert.Equal("Ctrl+Alt+Shift+D", Action("insert_datetime").Keys);

        Assert.Null(_rt.SetShortcut("insert_datetime", "main", p, take: true));
        var lost = Action("password_generator");
        Assert.Equal(("Ctrl+Alt+Shift+P cannot be used: Insert Date/Time has it", true), (lost.Problem, lost.HeldByUs));
        Assert.Null(_rt.TakeShortcut(lost.Claim!));
        Assert.Null(Action("password_generator").Problem);
        Assert.NotNull(Action("insert_datetime").Problem);
    }

    [Fact]
    public void Keys_that_another_program_let_go_of_can_be_tried_again()
    {
        Keyboard.TakenByOthers.Add((Hyper, 'D'));
        _rt.SetEnabled("insert_datetime", true);
        var a = Action("insert_datetime");
        Assert.Equal(("Ctrl+Alt+Shift+D cannot be used: another program already uses it", false), (a.Problem, a.HeldByUs));
        Assert.Equal(a.Problem, _rt.TakeShortcut(a.Claim!));
        Keyboard.TakenByOthers.Clear();
        Assert.Null(_rt.TakeShortcut(a.Claim!));
        Assert.Null(Action("insert_datetime").Problem);
        Assert.True(Keyboard.IsOurs(Hyper, 'D'));
    }

    // --- the window -----------------------------------------------------------------------

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr mode, uint flags, uint access, IntPtr security);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool SetThreadDesktop(IntPtr desktop);
    [DllImport("user32.dll")] private static extern bool CloseDesktop(IntPtr desktop);

    // What the recorder tells the window, by hand.
    private Action<Modifiers, int>? _pressed;
    private readonly List<string> _hostSets = new();
    private bool _login, _loginWorks = true;

    // Before the first window of the process, as in the app: WinForms scales by it.
    [System.Runtime.CompilerServices.ModuleInitializer]
    internal static void LikeTheApp()
    {
        Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
        Application.EnableVisualStyles();
        // An error in an event is a failure here, not a dialog that nobody sees.
        Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException, threadScope: false);
    }

    private void OnWindow(Action<SettingsForm> test, float scale = 1)
    {
        Exception? failed = null;
        // Not an STA thread: that one has a hidden window from the start and must stay on its desktop.
        var thread = new Thread(() =>
        {
            var desktop = CreateDesktop($"hd-{Guid.NewGuid():N}", 0, 0, 0, 0x1FF /* all access */, 0);
            try
            {
                Assert.True(SetThreadDesktop(desktop), "no desktop of our own");
                using var form = new SettingsForm(new UiScreen(new Rectangle(0, 0, 1400, 900), new Rectangle(0, 0, (int)(1400 * scale), (int)(900 * scale)), scale),
                    () => _rt,
                    [
                        new HostSwitch("Start at login", "", () => _login, on =>
                        {
                            _hostSets.Add($"login {on}");
                            if (_loginWorks) _login = on;
                        }),
                        new HostSwitch("Caps Lock as Ctrl+Alt+Shift", "Hold it and press another key.", () => false, _ => { }),
                    ],
                    (_, pressed) =>
                    {
                        _pressed = pressed;
                        return new Disposer(() => _pressed = null);
                    });
                form.Show();
                Application.DoEvents();
                test(form);
            }
            catch (Exception e) { failed = e; }
            CloseDesktop(desktop);
        });
        thread.Start();
        thread.Join();
        if (failed != null) throw new Xunit.Sdk.XunitException(failed.ToString());
    }

    private static IEnumerable<Control> All(Control c) => c.Controls.Cast<Control>().SelectMany(x => All(x).Prepend(x));
    private static T Find<T>(Form form, string name) where T : Control =>
        All(form).OfType<T>().Single(c => c.Visible && (c.AccessibleName ?? c.Text) == name);
    private static void Click(Form form, string button) { Find<Button>(form, button).PerformClick(); Application.DoEvents(); }
    private static bool Says(Form form, string text) => All(form).OfType<Label>().Any(l => l.Visible && l.Text.Contains(text));

    private void Open(SettingsForm form, string? id)
    {
        var list = All(form).OfType<ListBox>().Single();
        list.SelectedIndex = id == null ? 0 : 1 + _rt.Features().ToList().FindIndex(f => f.Id == id);
        Application.DoEvents();
    }

    [Fact]
    public void Every_option_can_be_changed_and_reset() => OnWindow(form =>
    {
        int changed = 0;
        foreach (var f in _rt.Features())
        {
            Open(form, f.Id);
            foreach (var o in f.Options)
            {
                var editor = All(form).Single(c => c is CheckBox or ComboBox or TextBoxBase or UpDownBase && c.AccessibleName == o.Label && c.Parent is TableLayoutPanel);
                object want = o.Type switch
                {
                    "bool" => o.Value is not true,
                    "int" => o.Value is long n && n < o.Max ? n + 1 : o.Min!.Value,
                    "enum" => o.Choices.First(c => !Equals(c.Value, o.Value)).Value!,
                    "time" => "07:45",
                    _ => o.Key == "dir" ? "~/usage" : "%H:%M",
                };
                editor.Focus();
                if (editor is CheckBox box) box.Checked = (bool)want;
                else if (editor is ComboBox list) list.SelectedIndex = o.Choices.ToList().FindIndex(c => Equals(c.Value, want));
                else editor.Text = want.ToString();
                if (o.Type is "int" or "time" or "string") Assert.Null(Stored(f.Id, o.Key));   // not while it is typed
                All(form).OfType<ListBox>().Single().Focus();
                Application.DoEvents();
                Assert.Equal(want, Stored(f.Id, o.Key));
                Click(form, "Reset " + o.Label);
                Assert.Null(Stored(f.Id, o.Key));
                Assert.Equal(o.Value, Option(f.Id, o.Key).Value);
                changed++;
            }
        }
        Assert.Equal(23, changed);
    });

    [Fact]
    public void A_refused_number_stays_in_its_field_with_the_reason() => OnWindow(form =>
    {
        Open(form, "break_reminder");
        const string name = "Work interval (min)";
        var box = Find<SettingsForm.NumberBox>(form, name);
        box.Focus();
        box.Text = "200";
        All(form).OfType<ListBox>().Single().Focus();
        Application.DoEvents();
        Assert.True(Says(form, "Enter a whole number from 5 to 90. Still using 25."));
        Assert.True(Find<Button>(form, "Reset " + name).Visible);
        Assert.Null(Stored("break_reminder", "workMin"));
        form.Reload();                        // something else changed
        Assert.Equal("200", box.Text);
        for (box.Text = "89"; box.Text != "90"; ) box.UpButton();
        box.UpButton();                       // the arrows stop at the end
        Assert.Equal("90", box.Text);
        box.Focus();
        All(form).OfType<ListBox>().Single().Focus();
        Assert.Equal(90L, Stored("break_reminder", "workMin"));
        Assert.False(Says(form, "Still using"));
    });

    [Fact]
    public void Preview_does_not_show_the_saved_format_after_a_refusal() => OnWindow(form =>
    {
        _rt.SetEnabled("insert_datetime", true);
        Assert.Null(_rt.SetOption("insert_datetime", "customFormat", "saved"));
        Open(form, "insert_datetime");
        var label = Option("insert_datetime", "customFormat").Label;
        var box = Find<TextBox>(form, label);
        var preview = Find<Button>(form, "Preview: " + label);
        form.ActiveControl = box;
        box.Text = "%Q";
        form.ActiveControl = preview;
        Assert.True(Says(form, "Invalid format"));
        Click(form, "Preview: " + label);
        Assert.DoesNotContain(_panels.Alerts, alert => alert.Contains("saved"));

        form.ActiveControl = box;
        box.Text = "corrected";
        form.ActiveControl = preview;
        Click(form, "Preview: " + label);
        Assert.Contains("Preview:  corrected", _panels.Alerts);
    });

    [DllImport("user32.dll")] private static extern IntPtr SendMessage(IntPtr window, int message, IntPtr w, IntPtr l);

    [Fact]
    public void Enter_applies_and_escape_takes_back() => OnWindow(form =>
    {
        const int WM_KEYDOWN = 0x100;
        Open(form, "break_reminder");
        var box = Find<SettingsForm.NumberBox>(form, "Work interval (min)");
        var inner = box.Controls.OfType<TextBoxBase>().Single();
        box.Focus();
        box.Text = "33";
        SendMessage(inner.Handle, WM_KEYDOWN, (int)Keys.Enter, 0);
        Assert.Equal(33L, Stored("break_reminder", "workMin"));
        box.Text = "4";
        const int WM_ACTIVATE = 6;
        SendMessage(form.Handle, WM_ACTIVATE, 0, 0);    // to look something up elsewhere
        Assert.Equal(("4", 33L), (box.Text, Stored("break_reminder", "workMin")));
        box.Text = "44";
        SendMessage(inner.Handle, WM_KEYDOWN, (int)Keys.Escape, 0);
        Assert.Equal("33", box.Text);
        All(form).OfType<ListBox>().Single().Focus();
        Assert.Equal(33L, Stored("break_reminder", "workMin"));
    });

    [Fact]
    public void On_a_display_of_another_scale_it_is_laid_out_again() => OnWindow(form =>
    {
        const int WM_DPICHANGED = 0x2E0;
        Open(form, "insert_datetime");
        var (font, old) = (form.Font.Size, All(form).OfType<TableLayoutPanel>().First());
        var suggested = Marshal.AllocHGlobal(16);
        Marshal.Copy([10, 20, 1610, 1220], 0, suggested, 4);
        SendMessage(form.Handle, WM_DPICHANGED, 192 | 192 << 16, suggested);
        Marshal.FreeHGlobal(suggested);
        Application.DoEvents();
        Assert.Equal(new Rectangle(10, 20, 1600, 1200), form.Bounds);
        Assert.Equal(font * 2, form.Font.Size, 0.01);
        Assert.True(form.Font.Height > 0);    // raises once it is disposed
        Assert.True(old.IsDisposed);
        Assert.True(Says(form, "Custom format"));
        Assert.All(All(form).OfType<Label>().Where(l => l.Text == "Options"), l => Assert.Equal(font * 2, l.Font.Size, 0.01));
    });

    [Fact]
    public void What_is_typed_is_not_lost_with_the_window() => OnWindow(form =>
    {
        Open(form, "sleep_schedule");
        var at = Find<TextBox>(form, "Sleep at (HH:MM)");
        at.Focus();
        at.Text = "25:00";
        form.Close();
        Assert.False(form.IsDisposed);        // it says why, once
        Assert.True(Says(form, "Enter a time from 00:00 to 23:59"));
        at.Text = "23:15";
        form.Close();
        Assert.True(form.IsDisposed);
        Assert.Equal("23:15", Stored("sleep_schedule", "sleepAt"));
    });

    [Fact]
    public void The_switch_follows_the_tray_and_shows_a_failure() => OnWindow(form =>
    {
        _settings.Set("hammerdeck.opt.password_generator.length", 3L);
        Open(form, "password_generator");
        var on = Find<CheckBox>(form, "Password Generator");
        Assert.False(on.Checked);
        on.Checked = true;
        Assert.True(Row("password_generator").Enabled);
        Assert.True(Says(form, "It could not start: Length: Enter a whole number from 8 to 128."));
        Assert.Contains(All(form).OfType<ListBox>().Single().Items.Cast<object>(), i => $"{i}" == "Password Generator, On, needs attention");
        _rt.SetEnabled("password_generator", false);   // in the tray menu
        form.Reload();
        Assert.False(on.Checked);
        Assert.False(Says(form, "It could not start"));
    });

    [Fact]
    public void A_shortcut_is_recorded_by_pressing_it() => OnWindow(form =>
    {
        _rt.SetEnabled("insert_datetime", true);
        _rt.SetEnabled("password_generator", true);
        Open(form, "insert_datetime");
        const string label = "Insert Date/Time";
        Click(form, "Change " + label);
        Assert.True(Says(form, "Press the new keys..."));
        _pressed!(Modifiers.None, 'A');       // it would be gone from every program
        Assert.True(Says(form, "Add Ctrl or Alt."));
        _pressed!(Modifiers.Alt, 'J');
        Assert.Null(_pressed);
        Assert.True(Keyboard.IsOurs(Modifiers.Alt, 'J'));
        Assert.True(Says(form, "Alt+J"));

        Click(form, "Change " + label);
        _pressed!(Modifiers.None, (int)Keys.Escape);
        Assert.Null(_pressed);
        Assert.True(Says(form, "Alt+J"));

        Click(form, "Change " + label);
        _pressed!(Hyper, 'P');
        Assert.True(Says(form, "Password Generator has Ctrl+Alt+Shift+P."));
        Click(form, "Cancel: " + label);
        Assert.Equal("Alt+J", Action("insert_datetime").Keys);
        Click(form, "Change " + label);
        _pressed!(Hyper, 'P');
        Click(form, "Use it here: " + label);
        Assert.Equal("Ctrl+Alt+Shift+P", Action("insert_datetime").Keys);

        Open(form, "password_generator");     // the other side of it
        Assert.True(Says(form, "Insert Date/Time has it"));
        Click(form, "Use it here: Password Generator");
        Assert.False(Says(form, "Insert Date/Time has it"));

        Open(form, "insert_datetime");
        Click(form, "Reset " + label);
        Assert.Equal(("Ctrl+Alt+Shift+D", null), (Action("insert_datetime").Keys, Action("insert_datetime").Problem));

        Click(form, "Change " + label);
        Open(form, null);                     // walked away from it
        Assert.Null(_pressed);
    });

    [Fact]
    public void Reload_cancels_a_shortcut_question_when_the_holder_changes() => OnWindow(form =>
    {
        _rt.SetEnabled("insert_datetime", true);
        _rt.SetEnabled("password_generator", true);
        Open(form, "insert_datetime");
        Click(form, "Change Insert Date/Time");
        _pressed!(Hyper, 'P');
        var use = Find<Button>(form, "Use it here: Insert Date/Time");
        Assert.True(Says(form, "Password Generator has Ctrl+Alt+Shift+P."));

        _rt.SetEnabled("password_generator", false);
        _rt.SetEnabled("plain_paste", true);
        Assert.Null(_rt.SetShortcut("plain_paste", "main", new Shortcut(Hyper, 'P'), take: false));
        form.Reload();
        use.PerformClick();
        Assert.Equal("Ctrl+Alt+Shift+D", Action("insert_datetime").Keys);
        Assert.False(use.Visible);
        Assert.False(Says(form, "Password Generator has"));
    });

    [Theory]
    [InlineData(16)]
    [InlineData(32)]
    [InlineData(64)]
    public void The_icon_has_a_picture_for_each_scale(int size)
    {
        using var icon = HostContext.AppIcon(new Size(size, size));
        using var picture = icon.ToBitmap();
        Assert.Equal(new Size(size, size), picture.Size);
        Assert.Equal(0, picture.GetPixel(0, 0).A);          // round corners
        var top = picture.GetPixel(size / 2, size / 8);     // the blue tile
        Assert.True(top.A == 255 && top.B > 150 && top.B > top.R + 80, $"{top}");
    }

    [Fact]
    public void A_switch_that_cannot_be_set_goes_back() => OnWindow(form =>
    {
        var login = Find<CheckBox>(form, "Start at login");
        login.Checked = true;
        Assert.True(_login);
        _loginWorks = false;
        login.Checked = false;
        Assert.True(login.Checked);
        Assert.Equal(["login True", "login False"], _hostSets);
        _login = false;                       // in the tray menu
        form.ReloadGeneral();
        Assert.False(login.Checked);
        Assert.Equal(2, _hostSets.Count);
    });

    [Fact]
    public void It_lives_through_a_reload_that_fails() => OnWindow(form =>
    {
        Open(form, "bing_daily");
        var old = _rt;
        old.Dispose();
        _rt = new HostRuntime(_platform, _scheduler, _settings, _log, _widgets, _panels, new FakeHttp());   // not booted
        form.Reload();
        Assert.True(Says(form, "could not start its features"));
        _rt.Dispose();
        _rt = Boot();
        form.Reload();
        Open(form, "bing_daily");
        Assert.True(Says(form, "Runs by itself"));
    });

    // HD_PANEL_PNG=<path> keeps the renderings, to look at the layout.
    [Theory]
    [InlineData(1f)]
    [InlineData(2f)]
    public void Every_page_fits_and_every_control_is_reached_with_tab(float scale)
    {
        Keyboard.TakenByOthers.Add((CtrlShift, 'V'));
        foreach (var f in _rt.Features()) _rt.SetEnabled(f.Id, true);
        _settings.Set("hammerdeck.opt.break_reminder.workMin", 200L);
        _rt.SetShortcut("plain_paste", "type", new Shortcut(Modifiers.Alt, 0x70), take: false);
        OnWindow(form =>
        {
            foreach (var id in _rt.Features().Select(f => (string?)f.Id).Prepend(null))
            {
                Open(form, id);
                var parts = All(form).OfType<TableLayoutPanel>().ToList();
                var page = parts[0].Parent!;
                var shown = parts.SelectMany(All).Where(c => c.Visible && c.Parent is TableLayoutPanel or FlowLayoutPanel).ToList();
                foreach (var c in shown)
                {
                    var at = page.RectangleToClient(c.Parent!.RectangleToScreen(c.Bounds));
                    Assert.True(at.Left >= 0 && at.Right <= page.ClientSize.Width, $"{id}: {c.AccessibleName ?? c.Text} {at} of {page.ClientSize}");
                    if (c is Label or ButtonBase) Assert.True(c.Width >= c.PreferredSize.Width || c.Height > c.Font.Height * 3 / 2, $"{id}: {c.Text} is cut off");
                }
                foreach (var part in parts)
                {
                    var rows = part.Controls.Cast<Control>().Where(c => c.Visible).GroupBy(part.GetRow).OrderBy(g => g.Key).ToList();
                    for (int i = 1; i < rows.Count; i++)
                        Assert.True(rows[i].Min(c => c.Top) >= rows[i - 1].Max(c => c.Bottom), $"{id}: row {rows[i].Key} overlaps");
                }

                // Round once with Tab.
                var reached = new HashSet<Control>();
                for (Control? c = All(form).OfType<ListBox>().Single(); c != null && reached.Add(c);)
                {
                    form.ActiveControl = c;
                    form.SelectNextControl(c, forward: true, tabStopOnly: true, nested: true, wrap: true);
                    c = form.ActiveControl;
                }
                Assert.All(shown.Where(c => c is ButtonBase or ComboBox or TextBoxBase or UpDownBase && c.Enabled), c => Assert.Contains(c, reached));

                var keep = Environment.GetEnvironmentVariable("HD_PANEL_PNG");
                if (string.IsNullOrEmpty(keep)) continue;
                using var bmp = new Bitmap(form.Width, form.Height);
                form.DrawToBitmap(bmp, new Rectangle(Point.Empty, form.Size));
                bmp.Save($"{keep}-settings-{id ?? "general"}-{scale}.png", System.Drawing.Imaging.ImageFormat.Png);
            }
        }, scale);
    }
}

/// <summary>Which keys a recording takes, without a keyboard.</summary>
public class RecorderTests
{
    private const int LeftCtrl = 0xA2, RightAlt = 0xA5, LeftShift = 0xA0, Win = 0x5B, Enter = 0x0D;

    private readonly HashSet<int> _down = new();   // what Windows has as pressed
    private bool _caps;
    private readonly RecorderKeys _keys;

    public RecorderTests() => _keys = new RecorderKeys(_down.Contains, () => _caps);

    private bool Down(int key) => _keys.Take(key, true, out _);
    private (bool Taken, bool Done) Up(int key) => (_keys.Take(key, false, out var done), done);

    [Fact]
    public void A_combination_is_complete_when_its_key_is_up()
    {
        Assert.True(Down(LeftCtrl) && Down(RightAlt));
        Assert.Equal((0, Modifiers.Ctrl | Modifiers.Alt), (_keys.Key, _keys.Modifiers));
        Assert.True(Down('J') && Down('J') && Down('K'));   // held, and one too many
        Assert.Equal((true, false), Up('K'));
        Assert.Equal((true, false), Up(LeftCtrl));          // the order does not matter
        Assert.Equal((true, true), Up('J'));
        Assert.Equal(((int)'J', Modifiers.Ctrl | Modifiers.Alt), (_keys.Key, _keys.Modifiers));
        _keys.Clear();
        Assert.Equal((0, Modifiers.Alt), (_keys.Key, _keys.Modifiers));
        Assert.Equal((true, false), Up(RightAlt));
        Assert.Equal(Modifiers.None, _keys.Modifiers);
    }

    [Fact]
    public void The_key_that_started_it_is_not_recorded_and_not_left_down()
    {
        _down.Add(Enter);
        Assert.True(Down(Enter));                           // repeats, on the Cancel button now
        Assert.Equal(0, _keys.Key);
        Assert.Equal((false, false), Up(Enter));
    }

    [Fact]
    public void Escape_ends_it_whatever_else_seems_to_be_down()
    {
        Down(LeftCtrl);
        Down('J');                                          // and Windows shows its own screen
        Assert.True(Down(RecorderKeys.Escape));
        Assert.Equal((true, true), Up(RecorderKeys.Escape));
        Assert.Equal((RecorderKeys.Escape, Modifiers.None), (_keys.Key, _keys.Modifiers));
    }

    [Fact]
    public void Caps_lock_is_all_three_when_it_is_so_elsewhere()
    {
        _caps = true;
        Down(CapsKeys.CapsLock);
        Down('P');
        Assert.Equal(((int)'P', KeyNames.Hyper), (_keys.Key, _keys.Modifiers));
    }

    [Fact]
    public void Some_combinations_cannot_be_had()
    {
        Assert.Contains("Windows key", KeyNames.WhyNoShortcut(Modifiers.Win, 'E'));
        Assert.Contains("no name", KeyNames.WhyNoShortcut(Modifiers.Ctrl, CapsKeys.CapsLock));
        Assert.Contains("Shift+A alone", KeyNames.WhyNoShortcut(Modifiers.Shift, 'A'));
        Assert.Null(KeyNames.WhyNoShortcut(Modifiers.None, 0x70));   // F1
        Assert.Null(KeyNames.WhyNoShortcut(Modifiers.Alt, 'A'));
    }

    [Fact]
    public void Lua_names_come_back_as_the_same_keys()
    {
        for (int m = 0; m < 8; m++) Assert.Equal((Modifiers)m, KeyNames.ParseModifiers(KeyNames.LuaModifiers((Modifiers)m)));
        for (int key = 1; key < 256; key++) if (KeyNames.KeyName(key) is string name) Assert.Equal(key, KeyNames.ParseKey(name));
        Assert.Equal(["return", "delete", "escape"], new[] { 0x0D, 0x08, 0x1B }.Select(KeyNames.KeyName));
    }
}
