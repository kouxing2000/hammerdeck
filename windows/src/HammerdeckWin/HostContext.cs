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

    private readonly string _appDir;
    private readonly string _bootFile;
    private readonly NotifyIcon _tray;
    private readonly ToolStripMenuItem _widgetItem;
    private readonly ToolStripMenuItem _loginItem;
    private readonly StartAtLogin _login;
    private readonly WindowsPlatform _platform;
    private readonly IScheduler _scheduler;
    private readonly JsonSettings _settings;
    private readonly DailyLog _log;
    private readonly FormsWidgetHost _widgets = new();
    private HostRuntime? _runtime;

    public HostContext(string appDir, string bootFile, StartAtLogin login)
    {
        _appDir = appDir;
        _bootFile = bootFile;
        _login = login;
        _scheduler = new WinFormsScheduler(SynchronizationContext.Current!);
        _platform = new WindowsPlatform(_scheduler);
        _log = new DailyLog(_platform.DataDir);
        _settings = new JsonSettings(Path.Combine(_platform.DataDir, "settings.json"));
        _platform.SessionEnding += () =>
        {
            _log.Log("session ending: stopping features");
            _runtime?.StopAll();
        };

        _widgetItem = new ToolStripMenuItem("Show desktop widget", null, (_, _) => ToggleWidget());
        _loginItem = new ToolStripMenuItem("Start at login", null, (_, _) => ToggleStartAtLogin());
        var menu = new ContextMenuStrip();
        menu.Items.Add(new ToolStripMenuItem("Hammerdeck for Windows (preview)") { Enabled = false });
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(_widgetItem);
        menu.Items.Add("Open usage folder", null, (_, _) => OpenFolder(UsageDir()));
        menu.Items.Add("Open logs", null, (_, _) => OpenFolder(_log.Folder));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(_loginItem);
        menu.Items.Add("Reload", null, (_, _) => Restart());
        menu.Items.Add("Quit Hammerdeck", null, (_, _) => Quit());
        menu.Opening += (_, _) =>
        {
            _widgetItem.Checked = _settings.Get(WidgetKey) as bool? ?? true;
            _loginItem.Checked = _login.Enabled;
        };

        _tray = new NotifyIcon
        {
            Icon = MakeIcon(),
            Text = "Hammerdeck",
            ContextMenuStrip = menu,
            Visible = true,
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
        _platform.ResetForeground();
        var front = _platform.FrontmostApp();
        _log.Log($"host: frontmost {front?.Name ?? "none"} ({front?.Id ?? "-"}), idle {_platform.IdleSeconds():0}s, start at login {(_login.Enabled ? "on" : "off")}");
        _runtime = new HostRuntime(_platform, _scheduler, _settings, _log, _widgets);
        if (!_runtime.Boot(_bootFile, _appDir))
        {
            _tray.ShowBalloonTip(5000, "Hammerdeck", "The Lua platform failed to start. See Open logs.", ToolTipIcon.Error);
        }
    }

    private void Stop()
    {
        _runtime?.Dispose();
        _runtime = null;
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

    private void ToggleWidget()
    {
        bool on = _settings.Get(WidgetKey) as bool? ?? true;
        _settings.Set(WidgetKey, !on);
        _runtime?.OptionChanged("usage_stats", "showWidget");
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
