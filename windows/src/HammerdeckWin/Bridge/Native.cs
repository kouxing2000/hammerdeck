using System.Globalization;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Bridge;

/// <summary>
/// The Windows `native` table: the counterpart of Native.swift, sliced by domain
/// (Native.Apps.cs, Native.Panels.cs, ...) the way Native+*.swift is. Names and
/// argument shapes follow what app/platform/lua/adapter.lua calls. Only the
/// bindings Windows-supported features reach exist here; anything else reads as
/// nil and is logged once by the wrapper in LuaHost.
/// </summary>
/// <remarks>
/// Handle contract (adapter.lua): a binding that creates something live returns
/// an integer id, and <c>native.stop(id)</c> cancels it, idempotently.
/// </remarks>
public sealed partial class Native : IDisposable
{
    private readonly IPlatform _platform;
    private readonly IScheduler _scheduler;
    private readonly ISettings _settings;
    private readonly IHostLog _log;
    private readonly IWidgetHost _widgets;
    private readonly IPanelHost _panels;
    private readonly IHttp _http;
    private readonly Dictionary<long, IDisposable> _resources = new();
    private readonly HashSet<string> _loggedOnce = new();
    private long _nextId;

    public Native(IPlatform platform, IScheduler scheduler, ISettings settings, IHostLog log,
        IWidgetHost widgets, IPanelHost panels, IHttp http)
    {
        _platform = platform;
        _scheduler = scheduler;
        _settings = settings;
        _log = log;
        _widgets = widgets;
        _panels = panels;
        _http = http;
    }

    public IReadOnlyDictionary<string, NativeImpl> Bindings()
    {
        var b = new Dictionary<string, NativeImpl>(StringComparer.Ordinal);
        InstallCore(b);
        InstallApps(b);
        InstallUsageWidget(b);
        InstallPanels(b);
        InstallSystem(b);
        InstallInput(b);
        InstallClipboard(b);
        return b;
    }

    public int LiveResourceCount => _resources.Count;

    private void InstallCore(Dictionary<string, NativeImpl> b)
    {
        b["stop"] = a =>
        {
            if (_resources.Remove(a.Int(0), out var r)) r.Dispose();
            return null;
        };
        b["log"] = a => { _log.Log(a.OptStr(0) ?? ""); return null; };

        b["get_setting"] = a => _settings.Get(a.Str(0));
        b["set_setting"] = a => { _settings.Set(a.Str(0), a[1]); return null; };

        b["app_name"] = _ => "Hammerdeck";
        b["locale"] = _ => Locale(CultureInfo.CurrentUICulture);

        b["timer_every"] = a =>
        {
            var fn = a.Fn(1);
            var timer = _scheduler.Every(a.Num(0), () => fn.Invoke());
            return Track(Both(timer, fn));
        };
        b["timer_after"] = a =>
        {
            var fn = a.Fn(1);
            long id = 0;
            var timer = _scheduler.After(a.Num(0), () =>
            {
                _resources.Remove(id);
                fn.Invoke();
                fn.Dispose();
            });
            id = Track(Both(timer, fn));
            return id;
        };

        b["data_dir"] = _ => _platform.DataDir;
        b["home_dir"] = _ => _platform.HomeDir;
        b["mkdir"] = a => MakeDir(a.Str(0));
        b["remove_subdir"] = a => RemoveSubdir(a.Str(0), a.Str(1), a.Map(2));
    }

    // False when it cannot be made (the drive is gone, no access), as on macOS. Raising
    // instead would end the feature's callback half way.
    private bool MakeDir(string path)
    {
        try { Directory.CreateDirectory(path); return true; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
        {
            _log.Log($"mkdir {path}: {e.Message}");
            return false;
        }
    }

    /// <summary>The i18n catalog code: Simplified Chinese where the UI asks for it, else English.</summary>
    internal static string Locale(CultureInfo ui)
    {
        var name = ui.Name;
        if (!name.StartsWith("zh", StringComparison.OrdinalIgnoreCase)) return "en";
        bool traditional = name.Contains("Hant", StringComparison.OrdinalIgnoreCase)
            || name.EndsWith("TW", StringComparison.OrdinalIgnoreCase)
            || name.EndsWith("HK", StringComparison.OrdinalIgnoreCase)
            || name.EndsWith("MO", StringComparison.OrdinalIgnoreCase);
        return traditional ? "en" : "zh-Hans";
    }

    /// <summary>
    /// Retention sweep (adapter.removeSubdir): delete files in <c>base/rel</c> whose
    /// name is in <paramref name="headers"/> AND whose first line is that header,
    /// then the folder if it ended up empty. <c>base</c> must be absolute and inside
    /// home; <c>rel</c> one plain path segment. Never removes a non-empty folder.
    /// </summary>
    internal bool RemoveSubdir(string baseDir, string rel, IReadOnlyDictionary<string, object?> headers)
    {
        if (!Path.IsPathFullyQualified(baseDir)) return false;
        if (rel.Length == 0 || rel is "." or ".." || rel.IndexOfAny(['/', '\\', ':']) >= 0) return false;
        var home = Path.GetFullPath(_platform.HomeDir).TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        var dir = Path.GetFullPath(Path.Combine(baseDir, rel));
        if (!dir.StartsWith(home, StringComparison.OrdinalIgnoreCase) || !Directory.Exists(dir)) return false;

        bool removed = false;
        foreach (var file in Directory.EnumerateFiles(dir))
        {
            if (headers.GetValueOrDefault(Path.GetFileName(file)) is not string header) continue;
            string? first;
            using (var reader = new StreamReader(file)) first = reader.ReadLine();
            if (first == header)
            {
                File.Delete(file);
                removed = true;
            }
        }
        if (!Directory.EnumerateFileSystemEntries(dir).Any())
        {
            Directory.Delete(dir);
            removed = true;
        }
        return removed;
    }

    private long Track(IDisposable resource)
    {
        var id = ++_nextId;
        _resources[id] = resource;
        return id;
    }

    private static IDisposable Both(IDisposable first, IDisposable second) =>
        new Disposer(() => { first.Dispose(); second.Dispose(); });

    private void LogOnce(string key, string message)
    {
        if (_loggedOnce.Add(key)) _log.Log(message);
    }

    public void Dispose()
    {
        foreach (var r in _resources.Values.ToList())
        {
            try { r.Dispose(); }
            catch (Exception ex) { _log.Log($"native resource dispose failed: {ex.Message}"); }
        }
        _resources.Clear();
    }
}
