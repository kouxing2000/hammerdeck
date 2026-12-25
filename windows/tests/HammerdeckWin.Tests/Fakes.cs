using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

// Test doubles for the host seams, so the REAL shared Lua runs through the REAL
// bridge with the OS replaced (the C# twin of test/fake_adapter.lua, minus the
// adapter: here everything above `native` is production code).

internal sealed class FakePlatform(string home) : IPlatform
{
    public string HomeDir { get; } = home.Replace('\\', '/');
    public string DataDir => HomeDir + "/AppData/Hammerdeck";
    public string CacheDir => HomeDir + "/cache";
    public readonly List<string> Calls = new();
    public bool LockWorks { get; set; } = true;
    public bool WallpaperWorks { get; set; } = true;
    public double Idle { get; set; }
    public AppInfo? Frontmost { get; set; }
    public string? Title { get; set; }

    public double IdleSeconds() => Idle;
    public AppInfo? FrontmostApp() => Frontmost;
    public string? FocusedWindowTitle() => Title;
    public FakeKeyboard Keyboard { get; } = new();
    public FakeClipboard Clipboard { get; } = new();
    IKeyboard IPlatform.Keyboard => Keyboard;
    IClipboard IPlatform.Clipboard => Clipboard;
    public long Window { get; set; } = 41;
    public long FocusedWindow() => Window;
    public bool LockScreen() { Calls.Add("lock"); return LockWorks; }
    public void StartScreensaver() => Calls.Add("screensaver");
    public void SystemSleep() => Calls.Add("sleep");
    public bool SetWallpaper(string path, bool primaryOnly)
    {
        Calls.Add($"wallpaper {(primaryOnly ? "primary" : "all")} {path}");
        return WallpaperWorks;
    }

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

/// <summary>Shortcuts fire when a test hits them; what is sent is written down.</summary>
internal sealed class FakeKeyboard : IKeyboard
{
    public readonly Dictionary<(Modifiers, int), Action> Shortcuts = new();
    public readonly HashSet<(Modifiers, int)> TakenByOthers = new();
    public readonly HashSet<int> KeysDown = new();
    public readonly List<string> Sent = new();
    public Modifiers ModifiersDown { get; set; }
    public bool InReach { get; set; } = true;

    public IDisposable Register(Modifiers modifiers, int key, Action pressed)
    {
        if (TakenByOthers.Contains((modifiers, key))) throw new InvalidOperationException("another program already uses it");
        if (!Shortcuts.TryAdd((modifiers, key), pressed)) throw new InvalidOperationException("Hammerdeck already uses it");
        return new Disposer(() => Shortcuts.Remove((modifiers, key)));
    }

    public void Hit(Modifiers modifiers, int key) => Shortcuts[(modifiers, key)]();
    public bool IsOurs(Modifiers modifiers, int key) => Shortcuts.ContainsKey((modifiers, key));
    public Modifiers Held() => ModifiersDown;
    public bool IsDown(int key) => KeysDown.Contains(key);
    public bool CanReach(long window) => InReach;
    public void Press(Modifiers modifiers, int key) => Sent.Add($"press {KeyNames.Text(modifiers, ((char)key).ToString())}");
    public void Type(string text) => Sent.Add("type " + text);
}

internal sealed class FakeClipboard : IClipboard
{
    public long Version { get; private set; } = 7;
    public bool Secret { get; private set; }
    public string? Text { get; private set; }
    public bool Busy { get; set; }

    public string? ReadText() => Busy ? throw new InvalidOperationException("another program is using it") : Text;

    public long WriteText(string text, bool secret)
    {
        if (Busy) throw new InvalidOperationException("another program is using it");
        (Text, Secret) = (text, secret);
        return ++Version;
    }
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

internal sealed class FakePanels : IPanelHost
{
    public readonly List<(string Title, string Text)> Notes = new();
    public readonly List<string> Alerts = new();
    public readonly List<FakeBanner> Banners = new();
    public readonly List<FakeDialog> Dialogs = new();

    public readonly List<FakeHint> Hints = new();
    public FakeHint? OpenHint => Hints.SingleOrDefault(h => !h.Closed);

    public FakeDialog? OpenDialog => Dialogs.SingleOrDefault(d => !d.Closed);
    public FakeBanner? OpenBanner => Banners.SingleOrDefault(b => !b.Closed);

    public void Notify(string title, string text) => Notes.Add((title, text));
    public void Alert(string text) => Alerts.Add(text);

    public IBanner ShowBanner(string text)
    {
        Banners.Add(new FakeBanner { Text = text });
        return Banners[^1];
    }

    public IDisposable ShowKeyHint(string title, string text)
    {
        Hints.Add(new FakeHint(title, text));
        return Hints[^1];
    }

    public IDisposable AskChoice(string title, IReadOnlyList<string> infos, IReadOnlyList<ChoiceItem> items, Action<int?> onDone)
    {
        Dialogs.Add(new FakeDialog(title, infos, items, onDone));
        return Dialogs[^1];
    }
}

internal sealed record FakeHint(string Title, string Text) : IDisposable
{
    public bool Closed { get; private set; }
    public void Dispose() => Closed = true;
}

internal sealed class FakeBanner : IBanner
{
    public string Text = "";
    public bool Closed { get; private set; }
    public void SetText(string text) => Text = text;
    public void Dispose() => Closed = true;
}

internal sealed record FakeDialog(string Title, IReadOnlyList<string> Infos, IReadOnlyList<ChoiceItem> Items,
    Action<int?> OnDone) : IDisposable
{
    public bool Closed { get; private set; }
    public void Choose(string startsWith) => OnDone(Items.ToList().FindIndex(i => i.Text.StartsWith(startsWith)));
    public void Dispose() => Closed = true;
}

/// <summary>Requests wait until the test answers them.</summary>
internal sealed class FakeHttp : IHttp
{
    public readonly List<FakeRequest> Requests = new();

    public IDisposable Get(Uri url, IReadOnlyDictionary<string, string> headers, Action<int, string?> done) =>
        Add(new FakeRequest(url.ToString(), null) { Headers = headers, Answer = done });

    public IDisposable Download(Uri url, string path, Action<bool> done) =>
        Add(new FakeRequest(url.ToString(), path) { Finish = done });

    private FakeRequest Add(FakeRequest r) { Requests.Add(r); return r; }
}

internal sealed record FakeRequest(string Url, string? Path) : IDisposable
{
    public IReadOnlyDictionary<string, string> Headers { get; init; } = new Dictionary<string, string>();
    public Action<int, string?> Answer { get; init; } = (_, _) => { };
    public Action<bool> Finish { get; init; } = _ => { };
    public bool Cancelled { get; private set; }
    public void Dispose() => Cancelled = true;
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
