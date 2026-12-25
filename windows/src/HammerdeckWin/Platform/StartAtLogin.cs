using Microsoft.Win32;

namespace HammerdeckWin.Platform;

/// <summary>
/// The per-user Run entry that starts Hammerdeck at sign-in. The registry is the only
/// record (no copy in settings.json), so the menu shows what Windows will really do.
/// </summary>
internal sealed class StartAtLogin(string command, string root = StartAtLogin.WindowsRoot)
{
    private const string WindowsRoot = @"Software\Microsoft\Windows\CurrentVersion";
    private const string ValueName = "Hammerdeck";

    private readonly string _runKey = root + @"\Run";
    // Where Task Manager's Startup page keeps its own on/off switch for Run entries.
    private readonly string _approvedKey = root + @"\Explorer\StartupApproved\Run";

    /// <summary>The entry for this exe, keeping an explicit --app so sign-in finds the same app/.</summary>
    public static StartAtLogin ForThisProcess(string[] args)
    {
        var command = $"\"{Environment.ProcessPath}\"";
        int i = Array.IndexOf(args, "--app");
        if (i >= 0 && i + 1 < args.Length)
        {
            // No trailing "\": in front of the closing quote it would escape it.
            var app = Path.TrimEndingDirectorySeparator(Path.GetFullPath(args[i + 1]));
            command += $" --app \"{app}\"";
        }
        return new StartAtLogin(command);
    }

    internal string Command => command;

    /// <summary>True only when sign-in will start THIS exe: an entry left by a moved
    /// checkout, or one switched off in Task Manager, reads as off.</summary>
    public bool Enabled
    {
        get
        {
            using var run = Registry.CurrentUser.OpenSubKey(_runKey);
            if (!string.Equals(run?.GetValue(ValueName) as string, command, StringComparison.OrdinalIgnoreCase))
                return false;
            using var approved = Registry.CurrentUser.OpenSubKey(_approvedKey);
            // The first byte is a state: odd means disabled. No value means never touched.
            return approved?.GetValue(ValueName) is not byte[] { Length: > 0 } state || (state[0] & 1) == 0;
        }
    }

    public void Set(bool on)
    {
        using var run = Registry.CurrentUser.CreateSubKey(_runKey);
        if (on) run.SetValue(ValueName, command);
        else run.DeleteValue(ValueName, throwOnMissingValue: false);
        // Either way the old Task Manager switch no longer applies; left at "disabled"
        // it would silently defeat turning this on.
        using var approved = Registry.CurrentUser.OpenSubKey(_approvedKey, writable: true);
        approved?.DeleteValue(ValueName, throwOnMissingValue: false);
    }
}
