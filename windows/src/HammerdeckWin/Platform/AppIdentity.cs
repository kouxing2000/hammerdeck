using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;

namespace HammerdeckWin.Platform;

// Window -> process -> the app name the Lua features see.
//
// Features key on macOS app names (usage_stats: EDITOR_APPS = { Code, Cursor },
// BROWSER_OPT["Google Chrome"], IGNORE_APPS.loginwindow), so the host spells the
// apps they care about the same way. Everything else falls back to the exe's
// FileDescription ("Microsoft Excel"), then to the exe name.
internal static class AppIdentity
{
    private static readonly Dictionary<string, string> KnownNames = new(StringComparer.OrdinalIgnoreCase)
    {
        ["chrome.exe"] = "Google Chrome",
        ["msedge.exe"] = "Microsoft Edge",
        ["firefox.exe"] = "Firefox",
        ["brave.exe"] = "Brave Browser",
        ["Code.exe"] = "Code",
        ["Code - Insiders.exe"] = "Code - Insiders",
        ["Cursor.exe"] = "Cursor",
        ["explorer.exe"] = "File Explorer",
        // The lock screen. macOS's counterpart is loginwindow, which features
        // already ignore (time spent locked is not app time).
        ["LockApp.exe"] = "loginwindow",
    };

    private static readonly ConcurrentDictionary<string, string> NameCache = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>Pure naming rule, separated out for tests.</summary>
    public static string NameFor(string exePath, string? fileDescription)
    {
        var exe = Path.GetFileName(exePath);
        if (KnownNames.TryGetValue(exe, out var known)) return known;
        // A running screensaver counts like the lock screen: nobody is using an app.
        if (exe.EndsWith(".scr", StringComparison.OrdinalIgnoreCase)) return "loginwindow";
        var desc = fileDescription?.Trim();
        if (!string.IsNullOrEmpty(desc)) return desc;
        return Path.GetFileNameWithoutExtension(exe);
    }

    public static WindowApp Resolve(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return default;
        Win32.GetWindowThreadProcessId(hwnd, out var pid);
        // Our own windows are never the app in use: the tray menu puts a hidden one in
        // front, and Reload would read it as the frontmost app.
        if (pid == 0 || pid == Environment.ProcessId) return default;
        // A protected process (some games) refuses even a limited open. It must still
        // count as an app, or its time goes to the one used before it.
        var path = ProcessPath(pid) ?? ExeName(pid);
        if (path == null) return default;

        // UWP apps sit inside ApplicationFrameHost; the real app owns a child window,
        // which is attached a moment AFTER the frame comes to the front on launch.
        bool pending = false;
        if (Path.GetFileName(path).Equals("ApplicationFrameHost.exe", StringComparison.OrdinalIgnoreCase))
        {
            var childPath = UwpChildPath(hwnd, pid);
            if (childPath != null) path = childPath;
            else pending = true;
        }

        var name = NameCache.GetOrAdd(path, p => NameFor(p, Describe(p)));
        return new WindowApp(new AppInfo(name, Path.GetFileName(path).ToLowerInvariant()), pending);
    }

    // The bare exe name from the system's process list, which needs no access to the
    // process itself. Null when it has already exited.
    internal static string? ExeName(uint pid)
    {
        try
        {
            using var p = Process.GetProcessById((int)pid);
            return p.ProcessName + ".exe";
        }
        catch { return null; }
    }

    private static string? Describe(string path)
    {
        try { return FileVersionInfo.GetVersionInfo(path).FileDescription; }
        catch { return null; }
    }

    private static string? ProcessPath(uint pid)
    {
        var h = Win32.OpenProcess(Win32.PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return null;
        try
        {
            var sb = new StringBuilder(1024);
            uint size = (uint)sb.Capacity;
            return Win32.QueryFullProcessImageName(h, 0, sb, ref size) ? sb.ToString() : null;
        }
        finally
        {
            Win32.CloseHandle(h);
        }
    }

    private static string? UwpChildPath(IntPtr frame, uint framePid)
    {
        string? found = null;
        Win32.EnumChildWindows(frame, (child, _) =>
        {
            Win32.GetWindowThreadProcessId(child, out var pid);
            if (pid != framePid)
            {
                found = ProcessPath(pid);
                return found == null;   // keep looking only if this one was unreadable
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
