using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

// Test doubles for the host seams, so the REAL shared Lua runs through the REAL
// bridge with the OS replaced (the C# twin of test/fake_adapter.lua, minus the
// adapter: here everything above `native` is production code).

internal sealed class FakePlatform(string home) : IPlatform
{
    public string HomeDir { get; } = home.Replace('\\', '/');
    public string DataDir => HomeDir + "/AppData/Hammerdeck";
    public double Idle { get; set; }
    public AppInfo? Frontmost { get; set; }
    public string? Title { get; set; }

    public double IdleSeconds() => Idle;
    public AppInfo? FrontmostApp() => Frontmost;
    public string? FocusedWindowTitle() => Title;

    public event Action<AppInfo>? AppActivated;
    public event Action<string>? SystemEvent;
    public event Action? SessionEnding;

    public void Activate(string name, string? title = null)
    {
        Frontmost = new AppInfo(name, name.ToLowerInvariant() + ".exe");
        Title = title;
        AppActivated?.Invoke(Frontmost);
    }

    public void Fire(string systemEvent) => SystemEvent?.Invoke(systemEvent);
    public void EndSession() => SessionEnding?.Invoke();
    public void Dispose() { }
}

/// <summary>Runs posted work only when drained; timers fire only when told to.</summary>
internal sealed class ManualScheduler : IScheduler
{
    private readonly Queue<Action> _posted = new();
    private readonly List<(double Seconds, Action Action, bool Repeat)> _timers = new();

    public void Post(Action action) => _posted.Enqueue(action);

    public IDisposable Every(double seconds, Action action) => Add(seconds, action, repeat: true);
    public IDisposable After(double seconds, Action action) => Add(seconds, action, repeat: false);

    private IDisposable Add(double seconds, Action action, bool repeat)
    {
        var entry = (seconds, action, repeat);
        _timers.Add(entry);
        return new Disposer(() => _timers.Remove(entry));
    }

    public int TimerCount => _timers.Count;

    public void Drain()
    {
        while (_posted.Count > 0) _posted.Dequeue()();
    }

    public void FireEvery(double seconds)
    {
        foreach (var t in _timers.Where(t => t.Repeat && t.Seconds == seconds).ToList()) t.Action();
        Drain();
    }

    /// <summary>Fire the pending one-shot timers of that length, once each.</summary>
    public void FireAfter(double seconds)
    {
        foreach (var t in _timers.Where(t => !t.Repeat && t.Seconds == seconds).ToList())
        {
            _timers.Remove(t);
            t.Action();
        }
        Drain();
    }
}

internal sealed class MemorySettings : ISettings
{
    public readonly Dictionary<string, object> Values = new();
    public object? Get(string key) => Values.GetValueOrDefault(key);

    public void Set(string key, object? value)
    {
        if (value == null) Values.Remove(key);
        else Values[key] = value;
    }
}

internal sealed class ListLog : IHostLog
{
    public readonly List<string> Lines = new();
    public void Log(string message) => Lines.Add(message);
}

internal sealed class FakeWidgets : IWidgetHost
{
    public readonly List<FakeWidget> Shown = new();

    public IUsageWidget ShowUsageWidget(int screenIndex)
    {
        var w = new FakeWidget(screenIndex);
        Shown.Add(w);
        return w;
    }
}

internal sealed class FakeWidget(int screen) : IUsageWidget
{
    public int Screen => screen;
    public object? Data { get; private set; }
    public bool Disposed { get; private set; }
    public void SetData(object? data) => Data = data;
    public void Dispose() => Disposed = true;
}

internal static class Repo
{
    /// <summary>The hammerdeck repo root: the nearest ancestor holding app/loader.lua.</summary>
    public static string Root
    {
        get
        {
            for (var d = new DirectoryInfo(AppContext.BaseDirectory); d != null; d = d.Parent)
                if (File.Exists(Path.Combine(d.FullName, "app", "loader.lua"))) return d.FullName.Replace('\\', '/');
            throw new InvalidOperationException("repo root (app/loader.lua) not found above " + AppContext.BaseDirectory);
        }
    }

    public static string AppDir => Root + "/app";
    public static string BootFile => Root + "/windows/lua/boot.lua";
}
