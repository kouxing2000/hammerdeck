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
    // Until there is a Settings window people edit this file by hand, so take what
    // hand-editing leaves behind.
    private static readonly JsonDocumentOptions Lenient =
        new() { AllowTrailingCommas = true, CommentHandling = JsonCommentHandling.Skip };

    private readonly string _path;
    private Dictionary<string, object> _values = new();
    private bool _saveBlocked;

    public JsonSettings(string path)
    {
        _path = path;
        Load();
    }

    /// <summary>What was wrong with the file at the last <see cref="Load"/>; null when it was fine.</summary>
    public string? LoadError { get; private set; }

    /// <summary>The copy kept of a file that could not be read; null when there is none.</summary>
    public string? BadCopy { get; private set; }

    /// <summary>
    /// Read the file again. One that cannot be read never throws and changes nothing in
    /// memory (at startup that means the defaults); it is copied to
    /// <see cref="BadCopy"/>, because the next Set rewrites the file itself.
    /// </summary>
    public void Load()
    {
        LoadError = BadCopy = null;
        _saveBlocked = false;
        try
        {
            _values = File.Exists(_path) ? Parse(File.ReadAllText(_path)) : new();
        }
        catch (Exception e) when (e is JsonException or IOException or UnauthorizedAccessException)
        {
            LoadError = e.Message;
            try { File.Copy(_path, _path + ".bad", overwrite: true); BadCopy = _path + ".bad"; }
            // Neither readable nor copyable: the only copy there is must not be replaced.
            catch (Exception c) when (c is IOException or UnauthorizedAccessException) { _saveBlocked = true; }
        }
    }

    private static Dictionary<string, object> Parse(string text)
    {
        using var doc = JsonDocument.Parse(text, Lenient);
        if (doc.RootElement.ValueKind != JsonValueKind.Object)
            throw new JsonException("the file must hold one { ... } object");
        var values = new Dictionary<string, object>();
        foreach (var p in doc.RootElement.EnumerateObject())
        {
            object? v = p.Value.ValueKind switch
            {
                JsonValueKind.True => true,
                JsonValueKind.False => false,
                JsonValueKind.String => p.Value.GetString(),
                JsonValueKind.Number => p.Value.TryGetInt64(out var l) ? (object)l : p.Value.GetDouble(),
                _ => null,
            };
            if (v != null) values[p.Name] = v;
        }
        return values;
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
        if (_saveBlocked) return;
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
