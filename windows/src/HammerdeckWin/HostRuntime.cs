using System.Text.RegularExpressions;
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

    public HostRuntime(IPlatform platform, IScheduler scheduler, ISettings settings, IHostLog log,
        IWidgetHost widgets, IPanelHost panels, IHttp http)
    {
        _log = log;
        Lua = new LuaHost(log);
        Native = new Native(platform, scheduler, settings, log, widgets, panels, http);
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

    /// <summary>The loaded features, as registry.describe() names them in the user's language.</summary>
    public IReadOnlyList<FeatureRow> Features()
    {
        if (_registry is not int r || Lua.CallField(r, "describe") is not List<object?> rows) return [];
        return rows.OfType<IReadOnlyDictionary<string, object?>>().Select(FeatureRow.From).ToList();
    }

    /// <summary>Switch a feature on or off, for good (registry.setEnabled).</summary>
    public void SetEnabled(string featureId, bool on)
    {
        if (_registry is int r) Lua.CallField(r, "setEnabled", featureId, on);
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

/// <param name="Times">The fixed times it acts at ("00:30", what happens), from its own schedule.</param>
/// <param name="Shortcuts">The keys it reacts to ("Ctrl+Alt+Shift+P", what happens).</param>
public sealed partial record FeatureRow(string Id, string Name, string Description, bool Enabled, string? Error,
    IReadOnlyList<(string At, string What)> Times, IReadOnlyList<(string Keys, string What)> Shortcuts)
{
    /// <summary>What a native said about the failure ("Ctrl+Shift+V cannot be used: ..."), in words
    /// for the user. Null for any other error, which is one for the log.</summary>
    public string? Reason => Error is string e && NativeError().Match(e) is { Success: true } m ? m.Groups[1].Value : null;

    [GeneratedRegex(@"native\.bind_\w+: (.+)")]
    private static partial Regex NativeError();

    internal static FeatureRow From(IReadOnlyDictionary<string, object?> d) => new(
        Str(d, "id"), Str(d, "name"), KeyNames.ForWindows(Str(d, "description")), d.GetValueOrDefault("enabled") is true,
        d.GetValueOrDefault("error") as string,
        Rows(d, "schedule").Where(e => e.GetValueOrDefault("at") is string)
            .Select(e => (Str(e, "at"), Str(e, "label"))).ToList(),
        Rows(d, "actions").Select(a => (Keys: Keys(a.GetValueOrDefault("trigger")), What: Str(a, "label")))
            .Where(a => a.Keys != null).Select(a => (a.Keys!, a.What)).ToList());

    // A trigger as triggers.lua stores it. Null for one that is not a shortcut (a schedule, an
    // event), or whose modifiers are misspelled in settings.json; Error tells about that.
    private static string? Keys(object? trigger)
    {
        if (trigger is not IReadOnlyDictionary<string, object?> t || Str(t, "type") is not ("hotkey" or "chord")) return null;
        try
        {
            var first = KeyNames.Text(KeyNames.ParseModifiers(Names(t, "mods")), Str(t, "key"));
            return string.Join(", ", Names(t, "follows").Select(KeyNames.KeyText).Prepend(first));
        }
        catch (ArgumentException) { return null; }
    }

    private static IEnumerable<string> Names(IReadOnlyDictionary<string, object?> d, string key) =>
        (d.GetValueOrDefault(key) as List<object?> ?? []).OfType<string>();

    private static IEnumerable<IReadOnlyDictionary<string, object?>> Rows(IReadOnlyDictionary<string, object?> d, string key) =>
        (d.GetValueOrDefault(key) as List<object?> ?? []).OfType<IReadOnlyDictionary<string, object?>>();

    private static string Str(IReadOnlyDictionary<string, object?> d, string key) => d.GetValueOrDefault(key) as string ?? "";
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
