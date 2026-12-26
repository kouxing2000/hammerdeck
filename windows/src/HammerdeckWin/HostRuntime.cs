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

/// <param name="Error">Why it is not running.</param>
/// <param name="Times">The fixed times it acts at ("00:30", what happens), from its own schedule.</param>
/// <param name="Shortcuts">The keys it reacts to ("Ctrl+Alt+Shift+P", what happens).</param>
/// <param name="Unusable">The shortcuts it runs without ("Ctrl+Shift+V cannot be used: ..."), in
/// words for the user.</param>
public sealed partial record FeatureRow(string Id, string Name, string Description, bool Enabled, string? Error,
    IReadOnlyList<(string At, string What)> Times, IReadOnlyList<(string Keys, string What)> Shortcuts,
    IReadOnlyList<string> Unusable)
{
    /// <summary>The feature in the tray menu, with what is wrong with it.</summary>
    public string Title => Error != null ? Name + " (failed, see Open logs)"
        : Unusable.Count > 0 ? Name + " (a shortcut is not working)" : Name;

    /// <summary>Its tooltip there: each shortcut that does not work and why, what the feature
    /// does, and its keys.</summary>
    public string ToolTip => string.Join("\n", Refusals.Select(why => why + ".").Append(Description)
        .Concat(Shortcuts.Select(s => $"{s.Keys}  {s.What}")));

    /// <summary>What a notification says about it, a line for each problem. Empty when there is none.</summary>
    public IReadOnlyList<string> Problems => Error != null && Refusals.Count == 0
        ? [$"{Name} failed to start. See Open logs."] : Refusals.Select(why => $"{Name}: {why}.").ToList();

    private IReadOnlyList<string> Refusals => Error == null ? Unusable
        : ShortcutRefusal(Error) is string why ? [why] : [];

    // What the native said about a shortcut. Null for any other error, which is one for the log.
    private static string? ShortcutRefusal(string error) =>
        ShortcutError().Match(error) is { Success: true } m ? m.Groups[1].Value : null;

    [GeneratedRegex(@"native\.bind_\w+: (.+)")]
    private static partial Regex ShortcutError();

    // A feature that is on can still be without a shortcut (platform/keyclaims.lua, `waiting`).
    // `err` is what the native said; without it, another shortcut of ours has the keys.
    private static string? Waiting(IReadOnlyDictionary<string, object?> action) =>
        action.GetValueOrDefault("waiting") is not IReadOnlyDictionary<string, object?> wait ? null
        : wait.GetValueOrDefault("err") is string error ? ShortcutRefusal(error) ?? error
        : Native.ShortcutRefused(Keys(action.GetValueOrDefault("trigger")) ?? "", "Hammerdeck already uses it");

    internal static FeatureRow From(IReadOnlyDictionary<string, object?> d) => new(
        Str(d, "id"), Str(d, "name"), KeyNames.ForWindows(Str(d, "description")), d.GetValueOrDefault("enabled") is true,
        d.GetValueOrDefault("error") as string,
        Rows(d, "schedule").Where(e => e.GetValueOrDefault("at") is string)
            .Select(e => (Str(e, "at"), Str(e, "label"))).ToList(),
        Rows(d, "actions").Select(a => (Keys: Keys(a.GetValueOrDefault("trigger")), What: Str(a, "label")))
            .Where(a => a.Keys != null).Select(a => (a.Keys!, a.What)).ToList(),
        Rows(d, "actions").Select(Waiting).OfType<string>().ToList());

    // A trigger as triggers.lua stores it. Null for one that is not a shortcut (a schedule, an
    // event), or whose modifiers are misspelled in settings.json; Unusable tells about that.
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
