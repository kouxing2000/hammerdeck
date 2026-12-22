namespace HammerdeckWin.Platform;

/// <summary>What a window resolves to.</summary>
/// <param name="App">Null when it is nobody's app: no window, or one of our own.</param>
/// <param name="Pending">A Store app's frame whose real window is not attached yet:
/// <paramref name="App"/> is only the frame host, so ask again shortly.</param>
internal readonly record struct WindowApp(AppInfo? App, bool Pending = false);

/// <summary>
/// Turns foreground-window events into app activations: one per app change, like
/// NSWorkspace, however many windows the app has.
/// </summary>
internal sealed class ForegroundTracker(
    Func<IntPtr> foreground, Func<IntPtr, WindowApp> resolve, IScheduler scheduler, Action<AppInfo> activated)
    : IDisposable
{
    internal const double RetrySeconds = 0.2;
    private const int MaxRetries = 10;

    private string? _lastAppName;
    private IDisposable? _retry;

    public AppInfo? Current() => resolve(foreground()).App;

    /// <summary>Compare later events with what is in front now. A runtime that starts
    /// reads Current() itself, so anything else coming to the front is news to it.</summary>
    public void Reset() => _lastAppName = Current()?.Name;

    public void OnForeground(IntPtr hwnd) => Report(hwnd, MaxRetries);

    private void Report(IntPtr hwnd, int retries)
    {
        _retry?.Dispose();
        _retry = null;
        var (app, pending) = resolve(hwnd);
        if (pending && retries > 0)
        {
            _retry = scheduler.After(RetrySeconds, () => { if (foreground() == hwnd) Report(hwnd, retries - 1); });
            return;
        }
        if (app == null || app.Name == _lastAppName) return;
        _lastAppName = app.Name;
        activated(app);
    }

    public void Dispose() => _retry?.Dispose();
}
