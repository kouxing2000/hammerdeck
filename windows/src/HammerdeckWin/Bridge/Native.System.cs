using HammerdeckWin.Platform;

namespace HammerdeckWin.Bridge;

// Power, wallpaper and network (macOS: Native+Input.swift, Native+Network.swift).
public sealed partial class Native
{
    private void InstallSystem(Dictionary<string, NativeImpl> b)
    {
        // macOS asks for a grant before an app may lock the screen or send keys. Windows has
        // none, and ctx refuses those calls without it.
        b["ax_trusted"] = _ => true;
        b["lock_screen"] = _ => _platform.LockScreen();
        b["start_screensaver"] = _ => { _platform.StartScreensaver(); return null; };
        b["system_sleep"] = _ => { _platform.SystemSleep(); return null; };

        b["cache_dir"] = _ => _platform.CacheDir;
        b["set_wallpaper"] = a => a.OptStr(1) switch
        {
            null or "" or "all" => _platform.SetWallpaper(a.Str(0), primaryOnly: false),
            "primary" or "main" => _platform.SetWallpaper(a.Str(0), primaryOnly: true),
            var mode => throw new ArgumentException($"display \"{mode}\" is not supported on Windows yet"),
        };

        b["http_get"] = a =>
        {
            var url = Url(a.Str(0));
            var headers = a.Map(1).Where(h => h.Value is string).ToDictionary(h => h.Key, h => (string)h.Value!);
            return OneShot(a.Fn(2), done => _http.Get(url, headers, (status, body) => done([(long)status, body])));
        };
        b["download_file"] = a =>
        {
            var url = Url(a.Str(0));
            var path = a.Str(1);
            return OneShot(a.Fn(2), done => _http.Download(url, path, ok => done([ok])));
        };
    }

    private static Uri Url(string s) =>
        Uri.TryCreate(s, UriKind.Absolute, out var url) && url.Scheme is "http" or "https"
            ? url : throw new ArgumentException($"not a web address: {s}");

    // Something that answers once, later, from any thread. stop(id) before the answer
    // cancels it and drops the callback, so a feature switched off half way through a
    // chain of requests never hears back.
    private long OneShot(LuaCallback fn, Func<Action<object?[]>, IDisposable> start)
    {
        long id = ++_nextId;
        IDisposable? running = null;
        _resources[id] = new Disposer(() => { running?.Dispose(); fn.Dispose(); });
        running = start(answer => _scheduler.Post(() =>
        {
            if (!_resources.Remove(id)) return;
            fn.Invoke(answer);
            fn.Dispose();
        }));
        return id;
    }
}
