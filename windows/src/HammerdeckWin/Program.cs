using HammerdeckWin.Platform;

namespace HammerdeckWin;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        // "--start-at-login on|off": change the sign-in entry and exit, without the tray
        // app. Ahead of the single-instance check, so it works while Hammerdeck runs.
        var login = StartAtLogin.ForThisProcess(args);
        int i = Array.IndexOf(args, "--start-at-login");
        if (i >= 0)
        {
            var value = i + 1 < args.Length ? args[i + 1] : "";
            if (value is not ("on" or "off")) return 2;
            login.Set(value == "on");
            return 0;
        }

        if (args.Contains("--quit")) return RunningCopy.Quit() ? 0 : 1;

        using var single = new Mutex(true, @"Local\Hammerdeck.Windows", out bool first);
        if (!first) return 0;

        ApplicationConfiguration.Initialize();
        // Installed up front: the tray app has no Control, so WinForms would not
        // install it on its own before the first posted callback.
        SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());

        var appDir = AppLocator.FindAppDir(args);
        var bootFile = AppLocator.FindBootFile();
        if (appDir == null || bootFile == null)
        {
            MessageBox.Show(
                "Hammerdeck could not find its Lua platform.\n\n" +
                $"app/ dir: {appDir ?? "not found (pass --app <dir> or set HAMMERDECK_APP_DIR)"}\n" +
                $"boot.lua: {bootFile ?? "missing next to the exe"}",
                "Hammerdeck", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }

        Application.Run(new HostContext(appDir, bootFile, login));
        return 0;
    }
}
