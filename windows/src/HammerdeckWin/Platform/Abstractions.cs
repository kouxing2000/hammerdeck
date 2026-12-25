namespace HammerdeckWin.Platform;

// The seams between the native bindings (Bridge/Native*.cs) and the OS. The real
// implementations live in this folder; the tests swap in fakes, so the shared
// Lua can be driven end to end without a desktop session.

/// <summary>An application as the Lua side sees it.</summary>
/// <param name="Name">Display name, spelled like macOS where a feature keys on it
/// ("Google Chrome", "Code"); see <see cref="AppIdentity"/>.</param>
/// <param name="Id">Stable identity, the bundle-id analogue: the lower-cased exe file name.</param>
public sealed record AppInfo(string Name, string Id);

public interface IPlatform : IDisposable
{
    string HomeDir { get; }
    string DataDir { get; }
    /// <summary>For files that can be fetched again (made on demand).</summary>
    string CacheDir { get; }
    double IdleSeconds();
    AppInfo? FrontmostApp();
    string? FocusedWindowTitle();

    /// <summary>False when Windows refused; the session is then still unlocked.</summary>
    bool LockScreen();
    void StartScreensaver();
    /// <summary>Returns at once; the PC goes to sleep a moment later.</summary>
    void SystemSleep();
    /// <param name="primaryOnly">Only the main display; else every display.</param>
    bool SetWallpaper(string path, bool primaryOnly);

    /// <summary>The frontmost APP changed (not merely the window). Raised on the UI thread.</summary>
    event Action<AppInfo>? AppActivated;

    /// <summary>"sleep", "wake", "screenLock", "screenUnlock", "screenChanged". UI thread.</summary>
    event Action<string>? SystemEvent;

    /// <summary>Windows is logging off or shutting down: flush now.</summary>
    event Action? SessionEnding;
}

public interface IScheduler
{
    void Post(Action action);
    IDisposable Every(double seconds, Action action);
    IDisposable After(double seconds, Action action);
}

public interface ISettings
{
    object? Get(string key);
    void Set(string key, object? value);
}

public interface IHostLog
{
    void Log(string message);
}

public interface IUsageWidget : IDisposable
{
    void SetData(object? data);
}

public interface IWidgetHost
{
    IUsageWidget ShowUsageWidget(int screenIndex);
}

/// <summary>The panels a feature can put on screen. UI thread only.</summary>
public interface IPanelHost
{
    /// <summary>A card in the corner, for a few seconds.</summary>
    void Notify(string title, string text);
    /// <summary>One short line in the middle of the screen, for a moment.</summary>
    void Alert(string text);
    IBanner ShowBanner(string text);
    /// <summary>
    /// A dialog with one button per item. <paramref name="onDone"/> gets the index of the
    /// chosen item, or null when it was closed without a choice, once. Disposing the
    /// dialog closes it without calling back.
    /// </summary>
    IDisposable AskChoice(string title, IReadOnlyList<string> infos, IReadOnlyList<ChoiceItem> items, Action<int?> onDone);
}

public interface IBanner : IDisposable
{
    void SetText(string text);
}

/// <param name="Icon">The feature's icon token ("symbol:lock"), an SF Symbol name.</param>
public sealed record ChoiceItem(string Text, string? Icon);

/// <summary>The host's only way out to the network. Callbacks may come on any thread;
/// disposing the returned handle cancels the transfer.</summary>
public interface IHttp
{
    /// <param name="done">HTTP status (0: no answer at all) and the body as UTF-8 text.</param>
    IDisposable Get(Uri url, IReadOnlyDictionary<string, string> headers, Action<int, string?> done);
    /// <summary>Save to <paramref name="path"/>, which is only touched once all of it has arrived.</summary>
    IDisposable Download(Uri url, string path, Action<bool> done);
}

internal sealed class Disposer(Action onDispose) : IDisposable
{
    private Action? _onDispose = onDispose;

    public void Dispose()
    {
        var a = _onDispose;
        _onDispose = null;
        a?.Invoke();
    }
}
