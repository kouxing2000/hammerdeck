using HammerdeckWin.Platform;
using HammerdeckWin.Ui;

namespace HammerdeckWin.Tests;

/// <summary>
/// The shared usage_stats Lua (app/features/usage_stats), booted by
/// windows/lua/boot.lua through the real bridge, writing real files. Only the OS
/// is faked: the clock is driven by offsetting os.time inside the Lua state,
/// because ctx.now() is adapter.now() is os.time().
/// </summary>
public class UsageStatsTests
{
    private readonly string _home = Directory.CreateTempSubdirectory("hd-home-").FullName;
    private readonly FakePlatform _platform;
    private readonly ManualScheduler _scheduler = new();
    private readonly MemorySettings _settings = new();
    private readonly ListLog _log = new();
    private readonly FakeWidgets _widgets = new();

    public UsageStatsTests()
    {
        _platform = new FakePlatform(_home)
        {
            Frontmost = new AppInfo("Code", "code.exe"),
            Title = "init.lua - hammerdeck - Visual Studio Code",
        };
    }

    private HostRuntime BootRuntime()
    {
        var rt = new HostRuntime(_platform, _scheduler, _settings, _log, _widgets);
        rt.Lua.Eval("""
            local real = os.time
            __clock = 0
            os.time = function(t) if t then return real(t) end return real() + __clock end
            """);
        Assert.True(rt.Boot(Repo.BootFile, Repo.AppDir), Logged());
        _scheduler.Drain();
        return rt;
    }

    private static void Advance(HostRuntime rt, int seconds) => rt.Lua.Eval($"__clock = __clock + {seconds}");

    private string Logged() => string.Join(Environment.NewLine, _log.Lines);

    private string UsageFile(HostRuntime rt, string suffix)
    {
        var day = (string)rt.Lua.Eval("return os.date('%Y-%m-%d', os.time())")!;
        return Path.Combine(_home, ".computer-usage", day[..7], day + suffix);
    }

    [Fact]
    public void Boot_enables_usage_stats_and_starts_its_timers()
    {
        var rt = BootRuntime();
        try
        {
            Assert.Equal(true, _settings.Get("hammerdeck.enabled.usage_stats"));
            Assert.Equal(3, _scheduler.TimerCount);   // flush, context poll, widget refresh
            Assert.Contains(_log.Lines, l => l.Contains("[hammerdeck-win] started; features=1"));
            // Everything the boot path and usage_stats reach is implemented here.
            Assert.DoesNotContain(_log.Lines, l => l.Contains("is not implemented by the Windows host"));
        }
        finally
        {
            rt.Dispose();
        }
        Assert.Equal(0, _scheduler.TimerCount);       // stopAll released every handle
    }

    [Fact]
    public void Focus_time_sessions_and_widget_flow_through_the_bridge()
    {
        var rt = BootRuntime();
        string appsCsv, sessionsCsv;
        try
        {
            appsCsv = UsageFile(rt, "-apps.csv");
            sessionsCsv = UsageFile(rt, ".csv");

            // Code (project from the Windows title) for 120s, then Chrome for 60s.
            Advance(rt, 120);
            _platform.Activate("Google Chrome", "GitHub - Google Chrome");
            _scheduler.Drain();
            Advance(rt, 60);
            _scheduler.FireEvery(600);

            var apps = File.ReadAllText(appsCsv);
            Assert.StartsWith("app,context,seconds\n", apps);
            Assert.Contains("\nCode,hammerdeck,120\n", apps);
            Assert.Contains("\nGoogle Chrome,,60\n", apps);   // site tracking is opt-in, off

            // The next flush rewrites the file in place: os.rename over an existing target.
            Advance(rt, 30);
            _scheduler.FireEvery(600);
            Assert.Contains("\nGoogle Chrome,,90\n", File.ReadAllText(appsCsv));

            // The widget is fed the feature's snapshot.
            _scheduler.FireEvery(60);
            var widget = Assert.Single(_widgets.Shown);
            var data = WidgetData.From(widget.Data);
            Assert.Equal("Code", data.Apps[0].App);
            Assert.Equal(120, data.Apps[0].Secs);
            Assert.Equal("hammerdeck", Assert.Single(data.Apps[0].Contexts).Name);
            Assert.Equal(210, data.Total);
            Assert.Equal(7, data.Week.Count);

            // Locking records the session: 210s -> 4 min (rounded).
            _platform.Fire("screenLock");
            _scheduler.Drain();
            var sessions = File.ReadAllText(sessionsCsv);
            Assert.StartsWith("wake_time,sleep_time,duration_min\n", sessions);
            Assert.Matches(@"\n\d\d:\d\d:\d\d,\d\d:\d\d:\d\d,4\n$", sessions);
        }
        finally
        {
            rt.Dispose();
        }

        Assert.True(_widgets.Shown[0].Disposed, "disable tears the widget down");
        Assert.DoesNotContain(_log.Lines, l => l.Contains("failed"));
    }

    [Fact]
    public void Shutdown_flushes_pending_focus_time()
    {
        var rt = BootRuntime();
        string appsCsv = UsageFile(rt, "-apps.csv");
        Advance(rt, 45);
        Assert.False(File.Exists(appsCsv));
        rt.Dispose();   // what the tray app does on Quit and on WM_ENDSESSION
        Assert.Contains("\nCode,hammerdeck,45\n", File.ReadAllText(appsCsv));
    }
}
