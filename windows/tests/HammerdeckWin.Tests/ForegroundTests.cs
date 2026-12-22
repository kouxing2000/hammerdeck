using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

public class ForegroundTests
{
    private const int Chrome = 1, Own = 2, Frame = 3, Mail = 4;

    private readonly Dictionary<IntPtr, WindowApp> _windows = new()
    {
        [Chrome] = new(new AppInfo("Google Chrome", "chrome.exe")),
        [Own] = default,
        [Frame] = new(new AppInfo("Application Frame Host", "applicationframehost.exe"), Pending: true),
        [Mail] = new(new AppInfo("Mail", "mail.exe")),
    };
    private readonly ManualScheduler _scheduler = new();
    private readonly List<string> _activated = new();
    private readonly ForegroundTracker _tracker;
    private IntPtr _front = Chrome;

    public ForegroundTests()
    {
        _tracker = new ForegroundTracker(() => _front, h => _windows[h], _scheduler, a => _activated.Add(a.Name));
        _tracker.Reset();
    }

    private void Front(int hwnd)
    {
        _front = hwnd;
        _tracker.OnForeground(hwnd);
    }

    [Fact]
    public void Only_a_change_of_app_is_reported()
    {
        Front(Chrome);
        Front(Mail);
        Front(Mail);
        Front(Chrome);
        Assert.Equal(["Mail", "Google Chrome"], _activated);
    }

    // The tray menu puts our own window in front, so the runtime that Reload starts sees
    // no app. Going back to the app used before must be reported to it.
    [Fact]
    public void After_a_reload_returning_to_the_same_app_is_reported()
    {
        _front = Own;        // the hook skips our own process: no event
        _tracker.Reset();
        Assert.Null(_tracker.Current());
        Front(Chrome);
        Assert.Equal(["Google Chrome"], _activated);
    }

    [Fact]
    public void A_store_app_is_reported_once_its_window_is_attached()
    {
        Front(Frame);
        _scheduler.FireAfter(ForegroundTracker.RetrySeconds);
        Assert.Empty(_activated);
        _windows[Frame] = new(new AppInfo("Calculator", "calculatorapp.exe"));
        _scheduler.FireAfter(ForegroundTracker.RetrySeconds);
        Assert.Equal(["Calculator"], _activated);
        Assert.Equal(0, _scheduler.TimerCount);
    }

    [Fact]
    public void A_frame_left_before_it_resolved_is_forgotten()
    {
        Front(Frame);
        Front(Mail);
        _windows[Frame] = new(new AppInfo("Calculator", "calculatorapp.exe"));
        _scheduler.FireAfter(ForegroundTracker.RetrySeconds);
        Assert.Equal(["Mail"], _activated);
    }

    [Fact]
    public void A_frame_that_never_resolves_falls_back_to_the_frame_host()
    {
        Front(Frame);
        for (int i = 0; i < 20; i++) _scheduler.FireAfter(ForegroundTracker.RetrySeconds);
        Assert.Equal(["Application Frame Host"], _activated);
        Assert.Equal(0, _scheduler.TimerCount);
    }

    // The fallback for a process that refuses OpenProcess.
    [Fact]
    public void An_exe_name_comes_from_the_process_list()
    {
        var self = Path.GetFileName(Environment.ProcessPath!);
        Assert.Equal(self, AppIdentity.ExeName((uint)Environment.ProcessId), ignoreCase: true);
    }
}
