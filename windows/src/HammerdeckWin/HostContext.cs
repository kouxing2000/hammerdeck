using System.Diagnostics;
using System.Drawing.Drawing2D;
using HammerdeckWin.Platform;
using HammerdeckWin.Ui;

namespace HammerdeckWin;

/// <summary>The tray app: owns the platform services and the live HostRuntime.</summary>
internal sealed class HostContext : ApplicationContext
{
    private const string WidgetKey = "hammerdeck.opt.usage_stats.showWidget";
    private const string DirKey = "hammerdeck.opt.usage_stats.dir";
    private const string CapsKey = "hammerdeck.capsHyper";   // the macOS host has the same one

    private readonly string _appDir;
    private readonly string _bootFile;
    private readonly NotifyIcon _tray;
    private readonly ToolStripMenuItem _featuresItem;
    private readonly ToolStripMenuItem _widgetItem;
    private readonly ToolStripMenuItem _capsItem;
    private readonly ToolStripMenuItem _loginItem;
    private readonly StartAtLogin _login;
    private readonly WindowsPlatform _platform;
    private readonly IScheduler _scheduler;
    private readonly JsonSettings _settings;
    private readonly DailyLog _log;
    private readonly FormsWidgetHost _widgets = new();
    private readonly FormsPanelHost _panels = new();
    private readonly WebHttp _http;
    private HostRuntime? _runtime;

    public HostContext(string appDir, string bootFile, StartAtLogin login)
    {
        _appDir = appDir;
        _bootFile = bootFile;
        _login = login;
        _scheduler = new WinFormsScheduler(SynchronizationContext.Current!);
        _platform = new WindowsPlatform(_scheduler, m => _log?.Log(m));
        _log = new DailyLog(_platform.DataDir);
        _http = new WebHttp(_log.Log);
        _settings = new JsonSettings(Path.Combine(_platform.DataDir, "settings.json"));
        _platform.SessionEnding += () =>
        {
            _log.Log("session ending: stopping features");
            _runtime?.StopAll();
            _settings.Save();
        };
        // Posted: Quit destroys the window this arrives at.
        _platform.QuitRequested += () => _scheduler.Post(Quit);

        _featuresItem = new ToolStripMenuItem("Features");
        _featuresItem.DropDown.Items.Add("-");   // so that it opens; filled when the menu does
        _widgetItem = new ToolStripMenuItem("Show desktop widget", null, (_, _) => ToggleWidget());
        _capsItem = new ToolStripMenuItem("Caps Lock as Ctrl+Alt+Shift", null, (_, _) => ToggleCaps());
        _loginItem = new ToolStripMenuItem("Start at login", null, (_, _) => ToggleStartAtLogin());
        var menu = new ContextMenuStrip();
        menu.Items.Add(new ToolStripMenuItem("Hammerdeck for Windows (preview)") { Enabled = false });
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(_featuresItem);
        menu.Items.Add(_widgetItem);
        menu.Items.Add("Open usage folder", null, (_, _) => OpenFolder(UsageDir()));
        menu.Items.Add("Open logs", null, (_, _) => OpenFolder(_log.Folder));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(_capsItem);
        menu.Items.Add(_loginItem);
        menu.Items.Add("Reload", null, (_, _) => Restart());
        menu.Items.Add("Quit Hammerdeck", null, (_, _) => Quit());
        menu.Opening += (_, _) =>
        {
            ListFeatures(_featuresItem, _runtime?.Features() ?? [], ToggleFeature);
            _widgetItem.Checked = _settings.Get(WidgetKey) as bool? ?? true;
            _capsItem.Checked = _platform.CapsIsHyper;
            _loginItem.Checked = _login.Enabled;
        };

        _tray = new NotifyIcon
        {
            Icon = MakeIcon(),
            Text = "Hammerdeck",
            ContextMenuStrip = menu,
            Visible = true,
        };
        _settings.SaveFailed += error =>
        {
            _log.Log($"host: settings.json could not be saved: {error}");
            _tray.ShowBalloonTip(5000, "Hammerdeck",
                "settings.json could not be saved. Your changes work for now, but may be lost when Hammerdeck quits. See Open logs.",
                ToolTipIcon.Warning);
        };

        Start();
    }

    private void Start()
    {
        if (_settings.LoadError is string error)
        {
            _log.Log($"host: settings.json could not be read: {error}");
            var kept = _settings.BadCopy is string copy ? $" Your version is kept as {Path.GetFileName(copy)}." : "";
            _tray.ShowBalloonTip(5000, "Hammerdeck", $"settings.json could not be read, so it was not used.{kept}", ToolTipIcon.Warning);
        }
        ApplyCaps();
        _platform.ResetForeground();
        var front = _platform.FrontmostApp();
        _log.Log($"host: frontmost {front?.Name ?? "none"} ({front?.Id ?? "-"}), idle {_platform.IdleSeconds():0}s, start at login {(_login.Enabled ? "on" : "off")}, Caps Lock as a modifier {(_platform.CapsIsHyper ? "on" : "off")}");
        _runtime = new HostRuntime(_platform, _scheduler, _settings, _log, _widgets, _panels, _http);
        if (!_runtime.Boot(_bootFile, _appDir))
        {
            _tray.ShowBalloonTip(5000, "Hammerdeck", "The Lua platform failed to start. See Open logs.", ToolTipIcon.Error);
            return;
        }
        // A mistyped option (they are edited by hand) must not leave a feature off in silence.
        // Another program may have taken a shortcut since the last time.
        var failed = _runtime.Features().Where(f => f.Error != null).ToList();
        if (failed.Count > 0)
            _tray.ShowBalloonTip(5000, "Hammerdeck", string.Join("\n", failed.Select(Failure)), ToolTipIcon.Error);
    }

    internal static string Failure(FeatureRow f) => f.Reason is string reason
        ? $"{f.Name} is not running. {reason}." : $"{f.Name} failed to start. See Open logs.";

    private void Stop()
    {
        _runtime?.Dispose();
        _runtime = null;
        _settings.Save();   // once more, if an earlier one failed
    }

    private void Restart()
    {
        _log.Log("reload requested");
        _settings.Load();   // first: anything saved while stopping must not undo the user's edit
        Stop();
        Start();
    }

    private void Quit()
    {
        Stop();
        _tray.Visible = false;
        _platform.Dispose();
        ExitThread();
    }

    // Filled anew each time the menu opens.
    internal static void ListFeatures(ToolStripMenuItem menu, IReadOnlyList<FeatureRow> features, Action<FeatureRow> toggle)
    {
        foreach (var old in menu.DropDownItems.Cast<ToolStripItem>().ToList()) old.Dispose();
        foreach (var f in features)
        {
            var item = new ToolStripMenuItem(f.Error == null ? f.Name : f.Name + " (failed, see Open logs)")
            {
                Checked = f.Enabled, ToolTipText = ToolTip(f),
                ShortcutKeyDisplayString = string.Join("  ", f.Shortcuts.Select(s => s.Keys)),
            };
            item.Click += (_, _) => toggle(f);
            menu.DropDownItems.Add(item);
        }
        menu.Enabled = menu.DropDownItems.Count > 0;
    }

    private static string ToolTip(FeatureRow f) => string.Join("\n", new[] { f.Reason is string reason ? reason + "." : null, f.Description }
        .Concat(f.Shortcuts.Select(s => $"{s.Keys}  {s.What}")).Where(line => line != null));

    private void ToggleFeature(FeatureRow feature)
    {
        _runtime?.SetEnabled(feature.Id, !feature.Enabled);
        var now = _runtime?.Features().FirstOrDefault(f => f.Id == feature.Id);
        if (now?.Error != null)
            _tray.ShowBalloonTip(5000, "Hammerdeck", Failure(now), ToolTipIcon.Error);
        // What it does at a fixed time (sleep_schedule) or on a shortcut is said when it is
        // switched on: nothing else shows it.
        else if (now is { Enabled: true } && now.Times.Concat(now.Shortcuts).ToList() is { Count: > 0 } facts)
            _panels.Notify(now.Name, string.Join("\n", facts.Select(f => $"{f.Item1}  {f.Item2}")));
    }

    private void ToggleWidget()
    {
        bool on = _settings.Get(WidgetKey) as bool? ?? true;
        _settings.Set(WidgetKey, !on);
        _runtime?.OptionChanged("usage_stats", "showWidget");
    }

    private void ToggleCaps()
    {
        _settings.Set(CapsKey, !_platform.CapsIsHyper);
        if (!ApplyCaps()) _settings.Set(CapsKey, false);
        else if (_platform.CapsIsHyper)
            _panels.Notify("Caps Lock is now Ctrl+Alt+Shift", "Hold it and press another key. Tap it twice for the normal Caps Lock.");
        else _panels.Notify("Caps Lock", "It works normally again.");
        _log.Log($"host: Caps Lock as a modifier {(_platform.CapsIsHyper ? "on" : "off")}");
    }

    private bool ApplyCaps()
    {
        try
        {
            _platform.CapsIsHyper = _settings.Get(CapsKey) is true;
            return true;
        }
        catch (System.ComponentModel.Win32Exception e)
        {
            _log.Log($"host: no keyboard hook for Caps Lock: {e.Message}");
            _tray.ShowBalloonTip(5000, "Hammerdeck", "Windows does not let Hammerdeck take over Caps Lock. See Open logs.", ToolTipIcon.Error);
            return false;
        }
    }

    private void ToggleStartAtLogin()
    {
        try
        {
            _login.Set(!_login.Enabled);
            _log.Log($"host: start at login {(_login.Enabled ? "on" : "off")}");
        }
        catch (Exception e) when (e is UnauthorizedAccessException or IOException or System.Security.SecurityException)
        {
            _log.Log($"host: start at login could not be changed: {e.Message}");
            _tray.ShowBalloonTip(5000, "Hammerdeck", "Windows refused to change the startup entry. See Open logs.", ToolTipIcon.Error);
        }
    }

    // Mirrors store.resolveDir for the default and ~ forms; good enough for "open".
    private string UsageDir()
    {
        var dir = _settings.Get(DirKey) as string;
        if (string.IsNullOrEmpty(dir)) dir = "~/.computer-usage";
        if (dir == "~") dir = _platform.HomeDir;
        else if (dir.StartsWith("~/", StringComparison.Ordinal)) dir = _platform.HomeDir + dir[1..];
        return Path.GetFullPath(dir);
    }

    // GetFullPath: our own paths use "/", which explorer.exe does not take in an argument.
    private static void OpenFolder(string dir)
    {
        dir = Path.GetFullPath(dir);
        Directory.CreateDirectory(dir);
        Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
    }

    // Three bars, drawn rather than shipped, so the skeleton carries no binary assets.
    private static Icon MakeIcon()
    {
        using var bmp = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            using var brush = new SolidBrush(Color.FromArgb(0x29, 0xB6, 0xF6));
            g.FillRectangle(brush, 3, 18, 7, 11);
            g.FillRectangle(brush, 12, 8, 7, 21);
            g.FillRectangle(brush, 21, 13, 7, 16);
        }
        return Icon.FromHandle(bmp.GetHicon());
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            Stop();
            _tray.Dispose();
        }
        base.Dispose(disposing);
    }
}
