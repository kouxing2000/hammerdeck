using System.Drawing;
using System.Reflection;
using System.Windows.Forms;
using HammerdeckWin.Platform;
using HammerdeckWin.Ui;

namespace HammerdeckWin.Tests;

/// <summary>The real panels, laid out for a display of a given scale but never shown.</summary>
public class PanelTests
{
    private static readonly ChoiceItem[] Items =
    [
        new("postpone 1 minute", "symbol:clock"), new("postpone 5 minutes", "symbol:clock.arrow.circlepath"),
        new("Start Screensaver", "symbol:moon.stars"), new("Lock Screen", "symbol:lock"),
        new("System Sleep & more", "symbol:powersleep"),
    ];

    private static UiScreen ScreenAt(float scale) =>
        new(new Rectangle(0, 0, 1280, 720), new Rectangle(0, 0, 1280, 680), scale);

    // Forms want an STA thread.
    private static void OnUi(Action test)
    {
        Exception? failed = null;
        var t = new Thread(() => { try { test(); } catch (Exception e) { failed = e; } });
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        t.Join();
        if (failed != null) throw new Xunit.Sdk.XunitException(failed.ToString());
    }

    // HD_PANEL_PNG=<path> keeps the renderings, to look at the layout.
    private static void Keep(Form form, string name)
    {
        using var bmp = new Bitmap(form.Width, form.Height);
        form.DrawToBitmap(bmp, new Rectangle(Point.Empty, form.Size));
        var keep = Environment.GetEnvironmentVariable("HD_PANEL_PNG");
        if (!string.IsNullOrEmpty(keep)) bmp.Save($"{keep}-{name}.png", System.Drawing.Imaging.ImageFormat.Png);
    }

    [Theory]
    [InlineData(1f)]
    [InlineData(2f)]
    public void The_dialog_has_a_button_per_choice_inside_its_frame(float scale) => OnUi(() =>
    {
        using var form = new ChoiceForm(ScreenAt(scale), "You have worked 25 minutes! Time to rest",
            ["Worked today: 3h 12m", "Elapsed today: 5h 40m"], Items, _ => { });
        var buttons = form.Controls.OfType<Button>().ToList();
        Assert.Equal(["Close", .. Items.Select(i => i.Text)], buttons.Select(b => b.AccessibleName));
        Assert.All(form.Controls.Cast<Control>(), c => Assert.True(form.ClientRectangle.Contains(c.Bounds), $"{c.Text} {c.Bounds}"));
        var rows = form.Controls.Cast<Control>().Where(c => c.AccessibleName != "Close").OrderBy(c => c.Top).ToList();
        for (int i = 1; i < rows.Count; i++) Assert.True(rows[i].Top >= rows[i - 1].Bottom, $"{rows[i].Text} overlaps");
        Assert.All(buttons.Skip(1), b => Assert.NotNull(b.Image));
        Assert.Equal((int)(400 * scale), form.Width);
        Keep(form, $"dialog-{scale}");
    });

    [Fact]
    public void A_click_that_was_already_on_its_way_chooses_nothing() => OnUi(() =>
    {
        var answers = new List<int?>();
        using var form = new ChoiceForm(ScreenAt(1f), "Time to rest", [], Items, answers.Add);
        form.Location = new Point(-9000, -9000);
        form.Show();
        var sleep = form.Controls.OfType<Button>().Last();
        sleep.PerformClick();
        Application.DoEvents();
        Assert.Empty(answers);
        Thread.Sleep(ChoiceForm.SettleMs + 50);
        sleep.PerformClick();
        Application.DoEvents();
        Assert.Equal([4], answers);
    });

    [Theory]
    [InlineData(1f)]
    [InlineData(2f)]
    public void Cards_grow_with_their_text_and_stack_upwards(float scale) => OnUi(() =>
    {
        using var one = new ToastForm(ScreenAt(scale), "Rest eyes in 25 minutes", "Rest at 14:25:00");
        using var two = new ToastForm(ScreenAt(scale), "Sleep Schedule",
            "00:20  First warning\n00:25  Countdown overlay\n00:30  Force system sleep\n01:00  Snooze hard cap");
        Assert.True(two.Height > one.Height);
        int used = one.PlaceInCorner(0, 10);
        two.PlaceInCorner(used, 10);
        Assert.True(two.Bottom < one.Top);
        Assert.True(one.Bottom < 680 && one.Right < 1280);
        Keep(two, $"card-{scale}");
        using var alert = new ToastForm(ScreenAt(scale), null, "You have worked 25 minutes!");
        Keep(alert, $"alert-{scale}");
        using var banner = new BannerForm(ScreenAt(scale), "System sleep in 4:50  --  Save your work!");
        Assert.Equal(1280, banner.Width);
        Keep(banner, $"banner-{scale}");
    });

    [Fact]
    public void The_dialog_is_in_alt_tab_and_the_cards_are_not() => OnUi(() =>
    {
        var style = typeof(Control).GetProperty("CreateParams", BindingFlags.Instance | BindingFlags.NonPublic)!;
        bool Hidden(Form f) => (((CreateParams)style.GetValue(f)!).ExStyle & Win32.WS_EX_TOOLWINDOW) != 0;
        using var dialog = new ChoiceForm(ScreenAt(1f), "Time to rest", [], Items, _ => { });
        using var card = new ToastForm(ScreenAt(1f), "a", "b");
        Assert.Equal([false, true], [Hidden(dialog), Hidden(card)]);
    });

    [Fact]
    public void The_tray_menu_lists_the_features_with_their_switches() => OnUi(() =>
    {
        FeatureRow bing = new("bing_daily", "Bing Daily Wallpaper", "Sets it.", false, null, [], [], []),
            sleep = new("sleep_schedule", "Sleep Schedule", "Sleeps.", true, "bad time", [], [], []),
            paste = new("plain_paste", "Plain Paste", "Pastes.", true, null, [], [("Ctrl+Shift+V", "Paste"), ("Ctrl+Alt+Shift+Y", "Type")], []),
            date = new("insert_datetime", "Insert Date", "Types it.", true, null, [], [], ["Ctrl+Alt+Shift+D cannot be used: why"]);
        using var menu = new ToolStripMenuItem("Features");
        menu.DropDownItems.Add("-");
        var toggled = new List<string>();
        for (int opened = 0; opened < 2; opened++) HostContext.ListFeatures(menu, [bing, sleep, paste, date], f => toggled.Add(f.Id));
        var items = menu.DropDownItems.Cast<ToolStripMenuItem>().ToList();
        Assert.Equal([false, true, true, true], items.Select(i => i.Checked));
        Assert.Equal("Bing Daily Wallpaper", items[0].Text);
        Assert.Equal("Sleep Schedule (failed, see Open logs)", items[1].Text);
        Assert.Equal("Insert Date (a shortcut is not working)", items[3].Text);
        Assert.Equal("Ctrl+Alt+Shift+D cannot be used: why.\nTypes it.", items[3].ToolTipText);
        Assert.Equal("Ctrl+Shift+V  Ctrl+Alt+Shift+Y", items[2].ShortcutKeyDisplayString);
        Assert.Equal("Pastes.\nCtrl+Shift+V  Paste\nCtrl+Alt+Shift+Y  Type", items[2].ToolTipText);
        items[0].PerformClick();
        Assert.Equal(["bing_daily"], toggled);
        HostContext.ListFeatures(menu, [], _ => { });
        Assert.False(menu.Enabled);
    });
}
