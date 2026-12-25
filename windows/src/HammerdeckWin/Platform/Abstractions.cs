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

    IKeyboard Keyboard { get; }
    IClipboard Clipboard { get; }
    /// <summary>The window that has the keyboard; 0 when there is none.</summary>
    long FocusedWindow();

    /// <summary>The frontmost APP changed (not merely the window). Raised on the UI thread.</summary>
    event Action<AppInfo>? AppActivated;

    /// <summary>"sleep", "wake", "screenLock", "screenUnlock", "screenChanged". UI thread.</summary>
    event Action<string>? SystemEvent;

    /// <summary>Windows is logging off or shutting down: flush now.</summary>
    event Action? SessionEnding;
}

public interface IKeyboard
{
    /// <summary>A shortcut that works in every app until it is disposed. It fires once however
    /// long it is held. UI thread.</summary>
    /// <exception cref="InvalidOperationException">Windows refused it; the message says why.</exception>
    IDisposable Register(Modifiers modifiers, int key, Action pressed);

    /// <summary>Register() holds this combination, so pressing it would come back to us.</summary>
    bool IsOurs(Modifiers modifiers, int key);

    /// <summary>The modifiers that are down right now.</summary>
    Modifiers Held();
    bool IsDown(int key);

    /// <summary>False when that window belongs to an app with more rights than ours ("Run as
    /// administrator"): Windows then drops the keys sent to it, without an error.</summary>
    bool CanReach(long window);
    /// <summary>Press a key once in the app in front. A modifier that is already down stays down.</summary>
    void Press(Modifiers modifiers, int key);
    /// <summary>Type a text into the app in front, whatever the keyboard layout. Windows takes only
    /// some thousand characters at a time and does not say when it drops the rest.</summary>
    void Type(string text);
}

/// <summary>All of these but Version raise, with a message that says why, when another program keeps
/// the clipboard for longer than a moment.</summary>
public interface IClipboard
{
    /// <summary>Another number for every change of the contents, and only then.</summary>
    long Version { get; }
    /// <summary>The program that wrote it asked for it not to be recorded.</summary>
    bool Secret { get; }
    string? ReadText();
    /// <param name="secret">Keep it out of the clipboard history and the cloud clipboard.</param>
    /// <returns>The generation of this write, or -1 if another app has already taken over.</returns>
    long WriteText(string text, bool secret);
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
    /// <summary>The keys that can follow the one just pressed; stays until it is disposed.</summary>
    IDisposable ShowKeyHint(string title, string text);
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
