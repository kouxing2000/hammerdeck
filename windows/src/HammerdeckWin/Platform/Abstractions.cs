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
    double IdleSeconds();
    AppInfo? FrontmostApp();
    string? FocusedWindowTitle();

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
