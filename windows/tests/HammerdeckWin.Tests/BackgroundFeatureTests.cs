using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

/// <summary>
/// The real break_reminder, sleep_schedule and bing_daily Lua, booted by
/// windows/lua/boot.lua over fakes. The clock is os.time inside the Lua state.
/// </summary>
public sealed class BackgroundFeatureTests : IDisposable
{
    private readonly FakePlatform _platform;
    private readonly ManualScheduler _scheduler = new();
    private readonly MemorySettings _settings = new();
    private readonly ListLog _log = new();
    private readonly FakePanels _panels = new();
    private readonly FakeHttp _http = new();
    private readonly HostRuntime _rt;

    public BackgroundFeatureTests()
    {
        _platform = new FakePlatform(Directory.CreateTempSubdirectory("hd-home-").FullName) { Idle = 10 };
        _rt = new HostRuntime(_platform, _scheduler, _settings, _log, new FakeWidgets(), _panels, _http);
        // A fixed Wednesday, 23:00, so that no test depends on when it runs.
        _rt.Lua.Eval("""
            local real = os.time
            __clock = real{ year = 2026, month = 12, day = 16, hour = 23, min = 0, sec = 0 }
            os.time = function(t) if t then return real(t) end return __clock end
            """);
        Assert.True(_rt.Boot(Repo.BootFile, Repo.AppDir), string.Join("\n", _log.Lines));
    }

    public void Dispose()
    {
        _rt.Dispose();
        Assert.Equal(0, _scheduler.TimerCount);
        // Nothing these features reach may be missing from the host, and nothing may raise.
        Assert.DoesNotContain(_log.Lines, l => l.Contains("is not implemented by the Windows host") || l.Contains("failed:"));
    }

    private void Advance(int seconds) => _rt.Lua.Eval($"__clock = __clock + {seconds}");

    private void Option(string feature, string key, object value) => _settings.Set($"hammerdeck.opt.{feature}.{key}", value);

    // --- the switches ---------------------------------------------------------------

    [Fact]
    public void New_features_are_listed_but_off_until_switched_on()
    {
        var on = _rt.Features().ToDictionary(f => f.Id, f => f.Enabled);
        Assert.Equal(new Dictionary<string, bool>
        {
            ["bing_daily"] = false, ["break_reminder"] = false, ["insert_datetime"] = false, ["password_generator"] = false,
            ["plain_paste"] = false, ["sleep_schedule"] = false, ["usage_stats"] = true,
        }, on);
        Assert.DoesNotContain(_settings.Values.Keys, k => k.StartsWith("hammerdeck.enabled.") && !k.EndsWith("usage_stats"));

        int timers = _scheduler.TimerCount;
        _rt.SetEnabled("sleep_schedule", true);
        Assert.Equal(true, _settings.Get("hammerdeck.enabled.sleep_schedule"));
        var row = _rt.Features().Single(f => f.Id == "sleep_schedule");
        Assert.True(row.Enabled);
        Assert.Null(row.Error);
        Assert.False(string.IsNullOrEmpty(row.Name));
        Assert.Contains(row.Times, t => t.At == "00:30");   // what the tray shows on switching it on

        _rt.SetEnabled("sleep_schedule", false);
        Assert.Equal(false, _settings.Get("hammerdeck.enabled.sleep_schedule"));
        Assert.Equal(timers, _scheduler.TimerCount);
    }

    [Fact]
    public void A_feature_that_cannot_start_says_why()
    {
        Option("sleep_schedule", "sleepAt", "half past twelve");
        _rt.SetEnabled("sleep_schedule", true);
        var row = _rt.Features().Single(f => f.Id == "sleep_schedule");
        Assert.Contains("bad time string", row.Error);
        Assert.Equal($"{row.Name} (failed, see Open logs)", row.Title);
        Assert.Equal([$"{row.Name} failed to start. See Open logs."], row.Problems);
        _log.Lines.Clear();   // this one did fail
    }

    // --- break_reminder ---------------------------------------------------------------

    private FakeDialog BreakDialog()
    {
        _rt.SetEnabled("break_reminder", true);
        Advance(25 * 60);
        _scheduler.FireAfter(25 * 60);
        return _panels.OpenDialog!;
    }

    [Fact]
    public void Break_reminder_announces_then_asks_and_postpones()
    {
        var dialog = BreakDialog();
        Assert.Contains("25", Assert.Single(_panels.Notes).Title);
        Assert.Contains("25", Assert.Single(_panels.Alerts));
        Assert.Equal(5, dialog.Items.Count);
        Assert.Equal(2, dialog.Infos.Count);
        Assert.Equal("symbol:lock", dialog.Items[3].Icon);

        dialog.OnDone(1);   // postpone 5 minutes
        Assert.True(dialog.Closed);
        Assert.Null(_panels.OpenDialog);
        Advance(5 * 60);
        _scheduler.FireAfter(5 * 60);
        Assert.NotNull(_panels.OpenDialog);
    }

    [Theory]
    [InlineData(2, "screensaver")]
    [InlineData(3, "lock")]
    [InlineData(4, "sleep")]
    public void Break_reminder_runs_the_chosen_rest(int row, string call)
    {
        BreakDialog().OnDone(row);
        Assert.Equal([call], _platform.Calls);
        Assert.Single(_panels.Alerts);   // no complaint about a refused lock
    }

    [Fact]
    public void A_refused_lock_is_reported()
    {
        _platform.LockWorks = false;
        BreakDialog().OnDone(3);
        Assert.Equal(2, _panels.Alerts.Count);
    }

    [Fact]
    public void Closing_the_dialog_postpones_one_minute_and_answers_only_once()
    {
        var dialog = BreakDialog();
        dialog.OnDone(null);
        dialog.OnDone(4);   // a second click that was already on its way
        Assert.Empty(_platform.Calls);
        Advance(60);
        _scheduler.FireAfter(60);
        Assert.NotNull(_panels.OpenDialog);
    }

    [Fact]
    public void Walking_away_from_the_dialog_counts_as_the_rest()
    {
        var dialog = BreakDialog();
        _platform.Idle = 121;
        _scheduler.FireEvery(5);
        Assert.True(dialog.Closed);
        Assert.Contains(_log.Lines, l => l.Contains("fresh timer"));
    }

    [Theory]
    [InlineData("screenLock")]
    [InlineData("sleep")]
    public void Leaving_the_pc_closes_the_dialog_without_an_answer(string systemEvent)
    {
        var dialog = BreakDialog();
        _platform.Fire(systemEvent);
        Assert.True(dialog.Closed);
        dialog.OnDone(4);
        Assert.Empty(_platform.Calls);
    }

    [Fact]
    public void Switching_it_off_closes_the_dialog()
    {
        var dialog = BreakDialog();
        _rt.SetEnabled("break_reminder", false);
        Assert.True(dialog.Closed);
        dialog.OnDone(4);
        Assert.Empty(_platform.Calls);
    }

    // --- sleep_schedule ---------------------------------------------------------------

    [Fact]
    public void Sleep_schedule_warns_counts_down_and_sleeps()
    {
        Option("sleep_schedule", "sleepAt", "23:15");
        _rt.SetEnabled("sleep_schedule", true);
        _scheduler.FireEvery(10);
        Assert.Null(_panels.OpenDialog);         // 15 min left

        Advance(6 * 60);
        _scheduler.FireEvery(10);
        Assert.Equal(2, _panels.OpenDialog!.Items.Count);   // 9 min left
        _panels.OpenDialog.OnDone(0);

        Advance(5 * 60);
        _scheduler.FireEvery(10);
        var banner = _panels.OpenBanner!;        // 4 min left
        Assert.Contains("4:00", banner.Text);
        Advance(10);
        _scheduler.FireEvery(10);
        Assert.Contains("3:50", banner.Text);
        Assert.Empty(_platform.Calls);

        Advance(3 * 60 + 45);
        _scheduler.FireEvery(10);
        Assert.Equal(["sleep"], _platform.Calls);
        Assert.True(banner.Closed);
    }

    [Fact]
    public void Snoozing_moves_the_sleep()
    {
        Option("sleep_schedule", "sleepAt", "23:09");
        _rt.SetEnabled("sleep_schedule", true);
        _scheduler.FireEvery(10);
        _panels.OpenDialog!.OnDone(1);
        Advance(9 * 60);
        _scheduler.FireEvery(10);
        Assert.Empty(_platform.Calls);
        Advance(15 * 60);
        _scheduler.FireEvery(10);
        Assert.Equal(["sleep"], _platform.Calls);
    }

    // --- bing_daily -------------------------------------------------------------------

    private const string Answer = """
        {"images":[{"enddate":"20261217","fullstartdate":"202612160800","url":"/th?id=OHR.Lake_EN-US1_1920x1080.jpg&pid=hp"}]}
        """;

    private string Picture => _platform.CacheDir + "/OHR.Lake_EN-US1_1920x1080.jpg";

    private void SwitchBingOn()
    {
        _rt.SetEnabled("bing_daily", true);
        _scheduler.FireAfter(5);
    }

    [Theory]
    [InlineData("all")]
    [InlineData("primary")]
    public void Bing_daily_downloads_the_picture_and_sets_it(string applyTo)
    {
        Option("bing_daily", "applyTo", applyTo);
        SwitchBingOn();
        var ask = Assert.Single(_http.Requests);
        Assert.StartsWith("https://www.bing.com/HPImageArchive.aspx", ask.Url);
        Assert.Contains("Mozilla", ask.Headers["User-Agent"]);
        ask.Answer(200, Answer);
        _scheduler.Drain();

        var download = _http.Requests[1];
        Assert.Equal(Picture, download.Path);
        Assert.Empty(_platform.Calls);
        download.Finish(true);
        _scheduler.Drain();
        Assert.Equal([$"wallpaper {applyTo} {Picture}"], _platform.Calls);

        _platform.Fire("screenChanged");   // a display was plugged in
        _scheduler.Drain();
        Assert.Equal(2, _platform.Calls.Count);
        _scheduler.FireEvery(3 * 60 * 60);   // the picture is still the current one: no request
        Assert.Equal(3, _platform.Calls.Count);
        Assert.Equal(2, _http.Requests.Count);
    }

    [Fact]
    public void Bing_daily_leaves_the_wallpaper_alone_when_offline()
    {
        SwitchBingOn();
        _http.Requests[0].Answer(0, null);
        _scheduler.Drain();
        Assert.Empty(_platform.Calls);
        Assert.Single(_http.Requests);
    }

    [Fact]
    public void Switching_bing_daily_off_cancels_the_download()
    {
        SwitchBingOn();
        _http.Requests[0].Answer(200, Answer);
        _scheduler.Drain();
        _http.Requests[1].Finish(true);      // arrived, but not delivered yet
        _rt.SetEnabled("bing_daily", false);
        _scheduler.Drain();
        Assert.True(_http.Requests[1].Cancelled);
        Assert.Empty(_platform.Calls);
    }
}
