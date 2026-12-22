using System.Text.Json;

namespace HammerdeckWin.Platform;

// The small real services: UI-thread scheduler, JSON settings, daily log.

internal sealed class WinFormsScheduler(SynchronizationContext ui) : IScheduler
{
    public void Post(Action action) => ui.Post(_ => action(), null);

    public IDisposable Every(double seconds, Action action)
    {
        var t = new System.Windows.Forms.Timer { Interval = ToInterval(seconds) };
        t.Tick += (_, _) => action();
        t.Start();
        return new Disposer(() => { t.Stop(); t.Dispose(); });
    }

    public IDisposable After(double seconds, Action action)
    {
        var t = new System.Windows.Forms.Timer { Interval = ToInterval(seconds) };
        var handle = new Disposer(() => { t.Stop(); t.Dispose(); });
        t.Tick += (_, _) => { handle.Dispose(); action(); };
        t.Start();
        return handle;
    }

    private static int ToInterval(double seconds) =>
        (int)Math.Clamp(seconds * 1000, 1, int.MaxValue);
}

/// <summary>
/// The macOS host keeps settings in the `Hammerdeck` defaults domain; here it is
/// one JSON object of scalars (bool / integer / number / string), the same value
/// shapes the Lua settings contract allows.
/// </summary>
internal sealed class JsonSettings : ISettings
{
    private readonly string _path;
    private readonly Dictionary<string, object> _values = new();

    public JsonSettings(string path)
    {
        _path = path;
        if (!File.Exists(path)) return;
        using var doc = JsonDocument.Parse(File.ReadAllText(path));
        foreach (var p in doc.RootElement.EnumerateObject())
        {
            object? v = p.Value.ValueKind switch
            {
                JsonValueKind.True => true,
                JsonValueKind.False => false,
                JsonValueKind.String => p.Value.GetString(),
                JsonValueKind.Number => p.Value.TryGetInt64(out var l) ? l : p.Value.GetDouble(),
                _ => null,
            };
            if (v != null) _values[p.Name] = v;
        }
    }

    public object? Get(string key) => _values.TryGetValue(key, out var v) ? v : null;

    public void Set(string key, object? value)
    {
        switch (value)
        {
            case null: _values.Remove(key); break;
            case bool or long or double or string: _values[key] = value; break;
            default: throw new ArgumentException($"settings hold scalars only, not {value.GetType().Name}");
        }
        Save();
    }

    private void Save()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
        var tmp = _path + ".tmp";
        var sorted = new SortedDictionary<string, object>(_values, StringComparer.Ordinal);
        File.WriteAllText(tmp, JsonSerializer.Serialize(sorted, new JsonSerializerOptions { WriteIndented = true }));
        File.Move(tmp, _path, overwrite: true);
    }
}

/// <summary>Daily log under DataDir/logs (14-day retention), plus the debugger.</summary>
internal sealed class DailyLog : IHostLog
{
    private const int RetentionDays = 14;
    private readonly string _dir;
    private readonly object _gate = new();

    public DailyLog(string dataDir)
    {
        _dir = Path.Combine(dataDir, "logs");
        Directory.CreateDirectory(_dir);
        foreach (var f in Directory.GetFiles(_dir, "*.log"))
        {
            try { if (File.GetLastWriteTime(f) < DateTime.Now.AddDays(-RetentionDays)) File.Delete(f); }
            catch (IOException) { }
        }
    }

    public string Folder => _dir;

    public void Log(string message)
    {
        var line = $"{DateTime.Now:HH:mm:ss.fff} {message}";
        System.Diagnostics.Debug.WriteLine(line);
        lock (_gate)
        {
            try { File.AppendAllText(Path.Combine(_dir, $"{DateTime.Now:yyyy-MM-dd}.log"), line + Environment.NewLine); }
            catch (IOException) { }
        }
    }
}
