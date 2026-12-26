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
/// shapes the Lua settings contract allows. Whatever else is in the file is not ours: it
/// stays there, as it is.
/// </summary>
internal sealed class JsonSettings : ISettings
{
    // People edit this file by hand, so take what that leaves behind.
    private static readonly JsonDocumentOptions Lenient =
        new() { AllowTrailingCommas = true, CommentHandling = JsonCommentHandling.Skip };

    private readonly string _path;
    private Dictionary<string, object> _values = new();              // in effect
    private readonly Dictionary<string, object?> _unsaved = new();   // set, not in the file yet (null: removed)
    private string? _badText;   // the content BadCopy holds, which a save may replace
    private bool _saveFailing;

    public JsonSettings(string path)
    {
        _path = path;
        Load();
    }

    /// <summary>What was wrong with the file at the last <see cref="Load"/>; null when it was fine.</summary>
    public string? LoadError { get; private set; }

    /// <summary>The copy kept of a file that could not be read; null when there is none.</summary>
    public string? BadCopy { get; private set; }

    /// <summary>A change could not be written. It is in effect and is written with the next
    /// one that can be; raised once until then.</summary>
    public event Action<string>? SaveFailed;

    /// <summary>
    /// Read the file again. One that cannot be read never throws and changes nothing in
    /// memory (at startup that means the defaults); it is copied to
    /// <see cref="BadCopy"/>, because the next Set rewrites the file itself.
    /// </summary>
    public void Load()
    {
        LoadError = BadCopy = _badText = null;
        string? text = null;
        try
        {
            text = ReadFile();
            _values = Scalars(Parse(text));
            Apply(_unsaved, _values);
        }
        catch (Exception e) when (IsFileTrouble(e))
        {
            LoadError = e.Message;
            try
            {
                File.Copy(_path, _path + ".bad", overwrite: true);
                (BadCopy, _badText) = (_path + ".bad", text);
            }
            // Neither readable nor copyable: Save leaves the only copy there is alone.
            catch (Exception c) when (c is IOException or UnauthorizedAccessException) { }
        }
    }

    private static bool IsFileTrouble(Exception e) => e is JsonException or IOException or UnauthorizedAccessException;

    // No file is the same as one with no settings.
    private string ReadFile() => File.Exists(_path) ? File.ReadAllText(_path) : "{}";

    private static void Apply(Dictionary<string, object?> changes, Dictionary<string, object> to)
    {
        foreach (var (key, value) in changes)
        {
            if (value == null) to.Remove(key);
            else to[key] = value;
        }
    }

    private static Dictionary<string, object> Parse(string text)
    {
        using var doc = JsonDocument.Parse(text, Lenient);
        if (doc.RootElement.ValueKind != JsonValueKind.Object)
            throw new JsonException("the file must hold one { ... } object");
        var content = new Dictionary<string, object>();
        foreach (var p in doc.RootElement.EnumerateObject()) content[p.Name] = p.Value.Clone();
        return content;
    }

    private static Dictionary<string, object> Scalars(Dictionary<string, object> content)
    {
        var values = new Dictionary<string, object>();
        foreach (var (key, element) in content)
        {
            var e = (JsonElement)element;
            object? v = e.ValueKind switch
            {
                JsonValueKind.True => true,
                JsonValueKind.False => false,
                JsonValueKind.String => e.GetString(),
                JsonValueKind.Number => e.TryGetInt64(out var l) ? (object)l : e.GetDouble(),
                _ => null,
            };
            if (v != null) values[key] = v;
        }
        return values;
    }

    public object? Get(string key) => _values.TryGetValue(key, out var v) ? v : null;

    /// <summary>Takes effect at once, also when it cannot be saved (<see cref="SaveFailed"/>).</summary>
    public void Set(string key, object? value)
    {
        switch (value)
        {
            case null: _values.Remove(key); break;
            case bool or long or double or string: _values[key] = value; break;
            default: throw new ArgumentException($"settings hold scalars only, not {value.GetType().Name}");
        }
        _unsaved[key] = value;
        Save();
    }

    // A sync client or virus scanner holds a new file for a moment: wait that out.
    private static void Replace(string from, string to)
    {
        for (int attempt = 1; ; attempt++)
        {
            try { File.Move(from, to, overwrite: true); return; }
            catch (Exception e) when (attempt < 4 && (e is IOException or UnauthorizedAccessException)) { Thread.Sleep(30); }
        }
    }

    /// <summary>
    /// Write what is not in the file yet, and only that: the user may have edited the file
    /// since it was read, and that edit waits there for the next <see cref="Load"/>.
    /// </summary>
    public void Save()
    {
        if (_unsaved.Count == 0) return;
        try
        {
            var text = ReadFile();
            var content = text == _badText ? new Dictionary<string, object>(_values) : Parse(text);
            Apply(_unsaved, content);
            Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
            var tmp = _path + ".tmp";
            var sorted = new SortedDictionary<string, object>(content, StringComparer.Ordinal);
            File.WriteAllText(tmp, JsonSerializer.Serialize(sorted, new JsonSerializerOptions { WriteIndented = true }));
            Replace(tmp, _path);
            _unsaved.Clear();
            _saveFailing = false;
        }
        catch (Exception e) when (IsFileTrouble(e))
        {
            if (_saveFailing) return;
            _saveFailing = true;
            SaveFailed?.Invoke(e.Message);
        }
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
