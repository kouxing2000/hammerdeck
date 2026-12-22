using HammerdeckWin.Bridge;
using HammerdeckWin.Platform;

namespace HammerdeckWin;

/// <summary>
/// One live Lua platform: state + native table + the booted registry. The tray
/// app makes one (and a new one on Reload); the tests make one over fakes.
/// </summary>
public sealed class HostRuntime : IDisposable
{
    private readonly IHostLog _log;
    private int? _registry;
    private bool _stopped;

    public HostRuntime(IPlatform platform, IScheduler scheduler, ISettings settings, IHostLog log, IWidgetHost widgets)
    {
        _log = log;
        Lua = new LuaHost(log);
        Native = new Native(platform, scheduler, settings, log, widgets);
        Lua.InstallNative(Native.Bindings());
    }

    public LuaHost Lua { get; }
    public Native Native { get; }
    public bool Booted => _registry != null;

    public bool Boot(string bootFile, string appDir)
    {
        _log.Log($"booting {bootFile} (app: {appDir})");
        _registry = Lua.Boot(bootFile, appDir);
        return _registry != null;
    }

    /// <summary>Tell an enabled feature one of its options changed (registry.optionChanged).</summary>
    public void OptionChanged(string featureId, string key)
    {
        if (_registry is int r) Lua.CallField(r, "optionChanged", featureId, key);
    }

    /// <summary>Stop every feature: usage_stats records the open session and flushes.
    /// Safe to call more than once.</summary>
    public void StopAll()
    {
        if (_stopped || _registry is not int r) return;
        _stopped = true;
        Lua.CallField(r, "stopAll");
    }

    public void Dispose()
    {
        StopAll();
        Native.Dispose();
        Lua.Dispose();
    }
}

internal static class AppLocator
{
    /// <summary>The shared app/ tree: --app &lt;dir&gt;, HAMMERDECK_APP_DIR, else the
    /// nearest ancestor of the exe holding app/loader.lua (the repo, in dev).</summary>
    public static string? FindAppDir(string[] args)
    {
        int i = Array.IndexOf(args, "--app");
        if (i >= 0 && i + 1 < args.Length) return Normalize(args[i + 1]);
        var env = Environment.GetEnvironmentVariable("HAMMERDECK_APP_DIR");
        if (!string.IsNullOrEmpty(env)) return Normalize(env);
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir != null; dir = dir.Parent)
        {
            if (File.Exists(Path.Combine(dir.FullName, "app", "loader.lua")))
                return Normalize(Path.Combine(dir.FullName, "app"));
        }
        return null;
    }

    /// <summary>windows/lua/boot.lua, copied next to the exe at build time.</summary>
    public static string? FindBootFile()
    {
        var beside = Path.Combine(AppContext.BaseDirectory, "lua", "boot.lua");
        return File.Exists(beside) ? Normalize(beside) : null;
    }

    private static string? Normalize(string path) =>
        Directory.Exists(path) || File.Exists(path) ? WindowsPlatform.Slashes(Path.GetFullPath(path)) : null;
}
