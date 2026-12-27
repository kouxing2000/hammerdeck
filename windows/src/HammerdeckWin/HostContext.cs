using System.Diagnostics;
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
    private SettingsForm? _window;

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
        _capsItem = new ToolStripMenuItem("Caps Lock as Ctrl+Alt+Shift", null, (_, _) => SetCaps(!_platform.CapsIsHyper));
        _loginItem = new ToolStripMenuItem("Start at login", null, (_, _) => SetStartAtLogin(!_login.Enabled));
        var menu = new ContextMenuStrip();
        menu.Items.Add(new ToolStripMenuItem("Hammerdeck for Windows (preview)") { Enabled = false });
        menu.Items.Add(new ToolStripSeparator());
        // Bold: what a double-click on the icon does.
        menu.Items.Add(new ToolStripMenuItem("Settings...", null, (_, _) => OpenSettings()) { Font = new Font(menu.Font, FontStyle.Bold) });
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
            Icon = AppIcon(SystemInformation.SmallIconSize),
            Text = "Hammerdeck",
            ContextMenuStrip = menu,
            Visible = true,
        };
        _tray.MouseDoubleClick += (_, e) => { if (e.Button == MouseButtons.Left) OpenSettings(); };
        _settings.SaveFailed += error =>
        {
            _log.Log($"host: settings.json could not be saved: {error}");
            _tray.ShowBalloonTip(5000, "Hammerdeck",
                "settings.json could not be saved. Your changes work for now, but may be lost when Hammerdeck quits. See Open logs.",
                ToolTipIcon.Warning);
        };

        Start();
    }

    private void OpenSettings()
    {
        if (_window == null)
        {
            _window = new SettingsForm(UiScreen.InUse(), () => _runtime,
            [
                new HostSwitch("Start at login", "", () => _login.Enabled, SetStartAtLogin),
                new HostSwitch("Caps Lock as Ctrl+Alt+Shift", "Hold it and press another key. Tap it twice for the normal Caps Lock.",
                    () => _platform.CapsIsHyper, SetCaps),
            ],
            (showing, pressed) =>
            {
                var recorder = new ShortcutRecorder(_scheduler, () => _platform.CapsIsHyper, showing, pressed);
                _platform.ForgetCaps();   // one that is down now comes up unseen by the other hook
                return recorder;
            });
            _window.Icon = AppIcon(SystemInformation.IconSize);
            _window.FormClosed += (_, _) => _window = null;
            _window.Show();
        }
        if (_window.WindowState == FormWindowState.Minimized) _window.WindowState = FormWindowState.Normal;
        _window.Activate();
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
        ReportProblems(_runtime.Features());
    }

    private void ReportProblems(IReadOnlyList<FeatureRow> features)
    {
        var problems = features.SelectMany(f => f.Problems).ToList();
        if (problems.Count > 0)
            _tray.ShowBalloonTip(5000, "Hammerdeck", string.Join("\n", problems),
                features.Any(f => f.Error != null) ? ToolTipIcon.Error : ToolTipIcon.Warning);
    }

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
        _window?.Reload();
        _window?.ReloadGeneral();
    }

    private void Quit()
    {
        _window?.Close();     // hands over what is being typed; it may stay open to refuse that
        _window?.Dispose();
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
            var item = new ToolStripMenuItem(f.Title)
            {
                Checked = f.Enabled, ToolTipText = f.ToolTip,
                ShortcutKeyDisplayString = string.Join("  ", f.Shortcuts.Select(s => s.Keys)),
            };
            item.Click += (_, _) => toggle(f);
            menu.DropDownItems.Add(item);
        }
        menu.Enabled = menu.DropDownItems.Count > 0;
    }

    private void ToggleFeature(FeatureRow feature)
    {
        _runtime?.SetEnabled(feature.Id, !feature.Enabled);
        _window?.Reload();
        var now = _runtime?.Features().FirstOrDefault(f => f.Id == feature.Id);
        if (now is { Problems.Count: > 0 }) ReportProblems([now]);
        // What it does at a fixed time (sleep_schedule) or on a shortcut is said when it is
        // switched on: nothing else shows it.
        else if (now is { Enabled: true } && now.Times.Concat(now.Shortcuts).ToList() is { Count: > 0 } facts)
            _panels.Notify(now.Name, string.Join("\n", facts.Select(f => $"{f.Item1}  {f.Item2}")));
    }

    private void ToggleWidget()
    {
        bool on = _settings.Get(WidgetKey) as bool? ?? true;
        _runtime?.SetOption("usage_stats", "showWidget", !on);
        _window?.Reload();
    }

    private void SetCaps(bool on)
    {
        _settings.Set(CapsKey, on);
        if (!ApplyCaps()) _settings.Set(CapsKey, false);
        else if (_platform.CapsIsHyper)
            _panels.Notify("Caps Lock is now Ctrl+Alt+Shift", "Hold it and press another key. Tap it twice for the normal Caps Lock.");
        else _panels.Notify("Caps Lock", "It works normally again.");
        _log.Log($"host: Caps Lock as a modifier {(_platform.CapsIsHyper ? "on" : "off")}");
        _window?.ReloadGeneral();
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

    private void SetStartAtLogin(bool on)
    {
        try
        {
            _login.Set(on);
            _log.Log($"host: start at login {(_login.Enabled ? "on" : "off")}");
        }
        catch (Exception e) when (e is UnauthorizedAccessException or IOException or System.Security.SecurityException)
        {
            _log.Log($"host: start at login could not be changed: {e.Message}");
            _tray.ShowBalloonTip(5000, "Hammerdeck", "Windows refused to change the startup entry. See Open logs.", ToolTipIcon.Error);
        }
        _window?.ReloadGeneral();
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

    /// <summary>The icon of the macOS app, in the size nearest to this one.</summary>
    internal static Icon AppIcon(Size size)
    {
        using var file = typeof(HostContext).Assembly.GetManifestResourceStream("Hammerdeck.ico")!;
        return new Icon(file, size);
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
