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
    private readonly FakePanels _panels = new();
    private readonly FakeHttp _http = new();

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
        var rt = new HostRuntime(_platform, _scheduler, _settings, _log, _widgets, _panels, _http);
        rt.Lua.Eval("""
            local real, start = os.time, os.time()
            __clock = 0
            os.time = function(t) if t then return real(t) end return start + __clock end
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
            Assert.Contains(_log.Lines, l => l.Contains("[hammerdeck-win] started; features=4"));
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

    private static long Seconds(string csv, string app) =>
        File.ReadAllLines(csv).Where(l => l.StartsWith(app + ",")).Sum(l => long.Parse(l[(l.LastIndexOf(',') + 1)..]));

    // Windows may suspend as soon as the notification returns, so nothing may be left
    // for a posted callback: that would run after the resume and count the whole sleep.
    [Fact]
    public void Going_to_sleep_is_recorded_before_the_notification_returns()
    {
        var rt = BootRuntime();
        try
        {
            string appsCsv = UsageFile(rt, "-apps.csv"), sessionsCsv = UsageFile(rt, ".csv");
            Advance(rt, 120);
            _platform.Activate("Google Chrome");   // still queued when the PC goes to sleep
            _platform.Fire("sleep");
            Assert.EndsWith(",2\n", File.ReadAllText(sessionsCsv));

            Advance(rt, 600);                      // asleep
            _scheduler.Drain();
            _platform.Fire("wake");
            _scheduler.Drain();
            Advance(rt, 40);
            _scheduler.FireEvery(600);
            Assert.InRange(Seconds(appsCsv, "Google Chrome"), 40, 60);
            Assert.InRange(Seconds(appsCsv, "Code"), 120, 140);
        }
        finally
        {
            rt.Dispose();
        }
    }

    [Fact]
    public void A_csv_open_in_excel_is_written_after_it_is_closed()
    {
        var rt = BootRuntime();
        try
        {
            string appsCsv = UsageFile(rt, "-apps.csv"), sessionsCsv = UsageFile(rt, ".csv");
            Advance(rt, 60);
            _platform.Fire("screenLock");
            _platform.Fire("screenUnlock");
            _scheduler.Drain();
            string sessions = File.ReadAllText(sessionsCsv), apps = File.ReadAllText(appsCsv);

            // Excel's way of opening a file: others may read it, not write or replace it.
            using (new FileStream(sessionsCsv, FileMode.Open, FileAccess.ReadWrite, FileShare.Read))
            using (new FileStream(appsCsv, FileMode.Open, FileAccess.ReadWrite, FileShare.Read))
            {
                Advance(rt, 180);
                _platform.Fire("screenLock");
            }
            Assert.Equal(sessions, File.ReadAllText(sessionsCsv));
            Assert.Equal(apps, File.ReadAllText(appsCsv));
            Assert.Contains(_log.Lines, l => l.Contains("could not write"));

            _scheduler.FireEvery(600);
            Assert.StartsWith(sessions, File.ReadAllText(sessionsCsv));
            Assert.EndsWith(",3\n", File.ReadAllText(sessionsCsv));
            Assert.InRange(Seconds(appsCsv, "Code"), 240, 260);
        }
        finally
        {
            rt.Dispose();
        }
    }

    // The storage folder is on a drive that is unplugged over midnight.
    [Fact]
    public void App_switches_still_count_while_the_storage_folder_is_missing()
    {
        var drive = Path.Combine(_home, "drive");
        _settings.Set("hammerdeck.opt.usage_stats.dir", drive + "\\usage");
        var rt = BootRuntime();
        try
        {
            Advance(rt, 60);
            _scheduler.FireEvery(600);
            Directory.Move(drive, drive + "-unplugged");
            File.WriteAllText(drive, "");      // so creating the folder fails, as on a missing drive

            Advance(rt, 86400);
            _platform.Idle = 86400;
            _platform.Activate("Google Chrome");
            _scheduler.Drain();
            _platform.Idle = 0;
            Advance(rt, 60);

            File.Delete(drive);
            Directory.Move(drive + "-unplugged", drive);
            _scheduler.FireEvery(600);
            var today = Path.GetFileName(UsageFile(rt, "-apps.csv"));
            var csv = Assert.Single(Directory.GetFiles(drive, today, SearchOption.AllDirectories));
            Assert.InRange(Seconds(csv, "Google Chrome"), 60, 80);
            Assert.DoesNotContain(_log.Lines, l => l.Contains("callback failed"));
        }
        finally
        {
            rt.Dispose();
        }
    }
}
