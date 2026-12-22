using HammerdeckWin.Platform;

namespace HammerdeckWin.Bridge;

// Apps, windows, idle, system events, browser context.
public sealed partial class Native
{
    private static readonly HashSet<string> SystemEvents =
        ["sleep", "wake", "screenLock", "screenUnlock", "screenChanged"];

    private void InstallApps(Dictionary<string, NativeImpl> b)
    {
        b["frontmost_app"] = _ => _platform.FrontmostApp()?.Name;
        b["frontmost_app_info"] = _ => AppTable(_platform.FrontmostApp());
        b["on_app_activated"] = a => SubscribeApps(a.Fn(0), app => app.Name);
        b["on_app_activated_info"] = a => SubscribeApps(a.Fn(0), AppTable);
        b["focused_window_title"] = _ => _platform.FocusedWindowTitle();
        b["idle_seconds"] = _ => _platform.IdleSeconds();

        b["on_system_event"] = a =>
        {
            var name = a.Str(0);
            var fn = a.Fn(1);
            if (!SystemEvents.Contains(name))
                LogOnce("event:" + name, $"on_system_event: \"{name}\" never fires on Windows yet");
            Action<string> handler = e => { if (e == name) _scheduler.Post(() => fn.Invoke()); };
            _platform.SystemEvent += handler;
            return Track(new Disposer(() => { _platform.SystemEvent -= handler; fn.Dispose(); }));
        };

        // TODO(windows): read the active tab (UI Automation on the address bar, or a
        // browser extension). usage_stats promises "incognito never recorded" for
        // Chrome, so that needs a reliable private-window check first. Until then
        // the answer is "no URL", which records the app with no site, as tracking
        // switched off does.
        b["browser_active_url"] = a =>
        {
            var app = a.Str(0);
            var cb = a.Fn(1);
            LogOnce("browser_active_url",
                $"browser_active_url({app}): not implemented on Windows yet, so no site is recorded");
            long id = Track(cb);   // stop(id) before the answer drops the callback
            _scheduler.Post(() =>
            {
                if (!_resources.Remove(id)) return;
                cb.Invoke("");
                cb.Dispose();
            });
            return id;
        };
    }

    // { name, bundleId }, each "" when there is no frontmost app (macOS shape).
    private static Dictionary<string, object?> AppTable(AppInfo? app) => new()
    {
        ["name"] = app?.Name ?? "",
        ["bundleId"] = app?.Id ?? "",
    };

    private long SubscribeApps(LuaCallback fn, Func<AppInfo, object?> payload)
    {
        Action<AppInfo> handler = app => _scheduler.Post(() => fn.Invoke(payload(app)));
        _platform.AppActivated += handler;
        return Track(new Disposer(() => { _platform.AppActivated -= handler; fn.Dispose(); }));
    }
}
