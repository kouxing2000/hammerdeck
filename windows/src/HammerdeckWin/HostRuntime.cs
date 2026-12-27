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
    private const string Failed = "That did not work. See Open logs in the tray menu.";

    private readonly IHostLog _log;
    private readonly IKeyboard _keyboard;
    private int? _registry;
    private int _claims;
    private bool _stopped;

    public HostRuntime(IPlatform platform, IScheduler scheduler, ISettings settings, IHostLog log,
        IWidgetHost widgets, IPanelHost panels, IHttp http)
    {
        _log = log;
        _keyboard = platform.Keyboard;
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
        if (_registry != null) _claims = Lua.Module("platform.keyclaims");
        return _registry != null;
    }

    /// <summary>The loaded features, as registry.describe() names them in the user's language.</summary>
    public IReadOnlyList<FeatureRow> Features()
    {
        if (_registry is not int r || Lua.CallField(r, "describe", true) is not List<object?> rows) return [];
        return rows.OfType<IReadOnlyDictionary<string, object?>>().Select(FeatureRow.From).ToList();
    }

    /// <summary>Switch a feature on or off, for good (registry.setEnabled).</summary>
    public void SetEnabled(string featureId, bool on)
    {
        if (_registry is int r) Lua.CallField(r, "setEnabled", featureId, on);
    }

    // What follows returns why it could not be done, in words for the user; null when it was.

    /// <summary>Give an option a new value; null is its default (registry.setOption).</summary>
    public string? SetOption(string featureId, string key, object? value) => Try(_registry, "setOption", featureId, key, value);

    /// <summary>The button beside an option (registry.runOptionAction).</summary>
    public string? RunOptionAction(string featureId, string key) => Try(_registry, "runOptionAction", featureId, key);

    /// <summary>
    /// Give an action another shortcut, or its default one when <paramref name="keys"/> is null.
    /// Whoever has it now keeps it unless <paramref name="take"/>: ask <see cref="Holder"/> first.
    /// </summary>
    public string? SetShortcut(string featureId, string actionId, Shortcut? keys, bool take)
    {
        if (keys != null && KeyNames.WhyNoShortcut(keys.Modifiers, keys.Key) is string why) return why;
        // Only a running feature registers the keys before Lua saves the change.
        var feature = Features().FirstOrDefault(f => f.Id == featureId);
        if (feature is not { Enabled: true, Error: null })
        {
            var target = keys ?? feature?.Actions.FirstOrDefault(a => a.Id == actionId)?.DefaultShortcut;
            if (target != null && !_keyboard.IsOurs(target.Modifiers, target.Key))
            {
                try { _keyboard.Register(target.Modifiers, target.Key, () => { }).Dispose(); }
                catch (InvalidOperationException e) { return Native.ShortcutRefused(target.Text, e.Message); }
            }
        }
        return keys == null ? Try(_registry, "clearTrigger", featureId, actionId, take)
            : Try(_registry, "setTrigger", featureId, actionId, keys.Spec, take);
    }

    /// <summary>Who would lose these keys if this action got them (null: its default ones), as a
    /// question for the user; null when nobody would (registry.rebindQuestion).</summary>
    public string? Holder(string featureId, string actionId, Shortcut? keys)
    {
        if (_registry is not int r || Lua.CallField(r, "rebindQuestion", featureId, actionId, keys?.Spec)
            is not IReadOnlyDictionary<string, object?> q) return null;
        var has = $"{q.GetValueOrDefault("holds")} has {keys?.Text ?? KeyNames.ForWindows(q.GetValueOrDefault("shortcut") as string ?? "")}";
        return q.GetValueOrDefault("off") is true ? $"{has}, and keeps it until this feature is on." : has + ".";
    }

    /// <summary>For an action whose shortcut is not working (<see cref="ActionRow.Claim"/>): take
    /// it from whoever of ours has it, or try again to get it from Windows (keyclaims.take).</summary>
    public string? TakeShortcut(string claim) => Try(_registry == null ? null : _claims, "take", claim);

    private string? Try(int? table, string field, params object?[] args) =>
        (table is int t ? Lua.CallField(t, field, 2, args) : null) switch
        {
            [true, ..] => null,
            [_, string why] => FeatureRow.ShortcutRefusal(why) ?? KeyNames.ForWindows(why),
            _ => Failed,
        };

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

/// <summary>A combination of keys, as the user presses it.</summary>
public sealed record Shortcut(Modifiers Modifiers, int Key)
{
    public string Text => KeyNames.Text(Modifiers, KeyNames.KeyName(Key));

    /// <summary>The same as a trigger of the shared Lua.</summary>
    internal Dictionary<string, object?> Spec => new()
    {
        ["type"] = "hotkey", ["mods"] = KeyNames.LuaModifiers(Modifiers), ["key"] = KeyNames.KeyName(Key),
    };
}

/// <summary>One option of a feature, as its manifest declares it and with what the user made of it.</summary>
/// <param name="Type">"bool", "int", "enum", "time" or "string".</param>
/// <param name="Changed">It has a value of its own, other than the default.</param>
/// <param name="Problem">Why the value cannot be used: somebody edited settings.json.</param>
/// <param name="Choices">For an enum: each value, and what the user calls it.</param>
/// <param name="Button">The label of a button that goes with it (<see cref="HostRuntime.RunOptionAction"/>).</param>
public sealed record OptionRow(string Key, string Type, string Label, string Hint, object? Value, bool Changed, string? Problem,
    long? Min, long? Max, IReadOnlyList<(object? Value, string Label)> Choices, string? Button);

/// <summary>One thing a feature does, and what makes it do it.</summary>
/// <param name="Keys">Its shortcut; null when it has none.</param>
/// <param name="Automatic">What starts it instead of the user, such as a schedule.</param>
/// <param name="Changed">The shortcut is not the default one.</param>
/// <param name="Problem">Why the shortcut does not work.</param>
/// <param name="Claim">With a problem that <see cref="HostRuntime.TakeShortcut"/> may solve.</param>
/// <param name="HeldByUs">It is another action of ours that has the keys.</param>
public sealed record ActionRow(string Id, string Label, string? Keys, string? Automatic, bool Changed, string? Problem,
    string? Claim, bool HeldByUs, Shortcut? DefaultShortcut);

/// <param name="Error">Why it is not running.</param>
/// <param name="Times">The fixed times it acts at ("00:30", what happens), from its own schedule.</param>
/// <param name="Shortcuts">The keys it reacts to ("Ctrl+Alt+Shift+P", what happens).</param>
/// <param name="Unusable">The shortcuts it runs without ("Ctrl+Shift+V cannot be used: ..."), in
/// words for the user.</param>
public sealed partial record FeatureRow(string Id, string Name, string Description, bool Enabled, string? Error,
    IReadOnlyList<(string At, string What)> Times, IReadOnlyList<(string Keys, string What)> Shortcuts,
    IReadOnlyList<string> Unusable)
{
    public IReadOnlyList<OptionRow> Options { get; init; } = [];
    public IReadOnlyList<ActionRow> Actions { get; init; } = [];

    /// <summary>Why it is not running, without where in the code it was found.</summary>
    public string? Reason => Error == null ? null : ShortcutRefusal(Error) ?? Position().Replace(Error, "");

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
    internal static string? ShortcutRefusal(string error) =>
        ShortcutError().Match(error) is { Success: true } m ? m.Groups[1].Value : null;

    [GeneratedRegex(@"native\.bind_\w+: (.+)")]
    private static partial Regex ShortcutError();

    [GeneratedRegex(@"^.*?\.lua:\d+: ")]
    private static partial Regex Position();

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
        Rows(d, "actions").Select(Waiting).OfType<string>().ToList())
    {
        Options = Rows(d, "options").Select(Option).ToList(),
        Actions = Rows(d, "actions").Select(Action).ToList(),
    };

    private static OptionRow Option(IReadOnlyDictionary<string, object?> o)
    {
        var stored = o.GetValueOrDefault("stored");
        var value = stored ?? o.GetValueOrDefault("default");
        var labels = o.GetValueOrDefault("labels") as List<object?>;
        return new OptionRow(Str(o, "key"), Str(o, "type"), KeyNames.ForWindows(Str(o, "label")), KeyNames.ForWindows(Str(o, "hint")),
            value, stored != null && !Equals(stored, o.GetValueOrDefault("default")), o.GetValueOrDefault("problem") as string,
            o.GetValueOrDefault("min") as long?, o.GetValueOrDefault("max") as long?,
            (o.GetValueOrDefault("values") as List<object?> ?? []).Select((v, i) => (v, labels?[i] as string ?? $"{v}")).ToList(),
            o.GetValueOrDefault("actionLabel") as string);
    }

    private static ActionRow Action(IReadOnlyDictionary<string, object?> a)
    {
        var trigger = a.GetValueOrDefault("trigger") as IReadOnlyDictionary<string, object?>;
        var keys = Keys(trigger);
        var original = a.GetValueOrDefault("defaultTrigger") as IReadOnlyDictionary<string, object?>;
        var wait = a.GetValueOrDefault("waiting") as IReadOnlyDictionary<string, object?>;
        bool ours = wait != null && wait.GetValueOrDefault("err") == null;
        return new ActionRow(Str(a, "id"), Str(a, "label"), keys,
            trigger != null && Str(trigger, "type") is not ("hotkey" or "chord") ? Str(a, "triggerDesc") : null,
            a.GetValueOrDefault("triggerOverridden") is true && keys != Keys(original),
            ours ? Native.ShortcutRefused(keys ?? "", Str(wait!, "by") + " has it") : Waiting(a),
            wait?.GetValueOrDefault("claim") as string, ours,
            original != null && Str(original, "type") == "hotkey"
                ? new Shortcut(KeyNames.ParseModifiers(Names(original, "mods")), KeyNames.ParseKey(Str(original, "key"))) : null);
    }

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
