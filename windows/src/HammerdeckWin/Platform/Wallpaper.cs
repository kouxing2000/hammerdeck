using System.Runtime.InteropServices;

namespace HammerdeckWin.Platform;

// The desktop picture, per display, through the shell's IDesktopWallpaper.
internal static class Wallpaper
{
    private static readonly BoundedCall Shell = new(TimeSpan.FromSeconds(3));

    /// <summary>False when there is no such file, or the shell refused or did not answer.</summary>
    public static bool Set(string path, bool primaryOnly, Action<string> log)
    {
        path = Path.GetFullPath(path);   // the shell does not take "/"
        if (!File.Exists(path)) return false;
        return Shell.Run(() => With(shell =>
        {
            var target = primaryOnly ? PrimaryMonitor(shell) : null;   // null = every display
            if (primaryOnly && target == null) return false;
            shell.SetWallpaper(target, path);
            return true;
        }), m => log($"wallpaper: {m}"));
    }

    /// <summary>The picture on the main display now; "" for none or a solid color.</summary>
    public static string Current() => With(shell => shell.GetWallpaper(PrimaryMonitor(shell)));

    private static T With<T>(Func<IDesktopWallpaper, T> use)
    {
        var shell = (IDesktopWallpaper)new DesktopWallpaperClass();
        try { return use(shell); }
        finally { Marshal.ReleaseComObject(shell); }
    }

    // The main display is the one at 0,0. A display that is known but not connected
    // has no rectangle, and asking for it fails.
    private static string? PrimaryMonitor(IDesktopWallpaper shell)
    {
        for (uint i = 0; i < shell.GetMonitorDevicePathCount(); i++)
        {
            var id = shell.GetMonitorDevicePathAt(i);
            try
            {
                var r = shell.GetMonitorRECT(id);
                if (r.Left == 0 && r.Top == 0 && r.Right > 0) return id;
            }
            // .NET turns some of the shell's error codes into other types.
            catch (Exception e) when (e is COMException or ArgumentException or IOException or UnauthorizedAccessException) { }
        }
        return null;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }

    [ComImport, Guid("C2CF3110-460E-4fc1-B9D0-8A1C0C9CC4BD")]
    private class DesktopWallpaperClass { }

    // Only the methods used here, which are the first ones: the order is the vtable's.
    [ComImport, Guid("B92B56A9-8B55-4E14-9A89-0199BBB6F93B"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDesktopWallpaper
    {
        void SetWallpaper([MarshalAs(UnmanagedType.LPWStr)] string? monitorId, [MarshalAs(UnmanagedType.LPWStr)] string wallpaper);
        [return: MarshalAs(UnmanagedType.LPWStr)] string GetWallpaper([MarshalAs(UnmanagedType.LPWStr)] string? monitorId);
        [return: MarshalAs(UnmanagedType.LPWStr)] string GetMonitorDevicePathAt(uint index);
        uint GetMonitorDevicePathCount();
        Rect GetMonitorRECT([MarshalAs(UnmanagedType.LPWStr)] string monitorId);
    }
}

/// <summary>
/// Calls into another process (Explorer), which may hang or be restarting: the caller, the
/// UI thread, waits no longer than <paramref name="limit"/>.
/// </summary>
internal sealed class BoundedCall(TimeSpan limit)
{
    private Thread? _last;

    /// <summary>The result of <paramref name="work"/>; false when it failed or took too long,
    /// or when an earlier one is still stuck.</summary>
    public bool Run(Func<bool> work, Action<string> log)
    {
        if (_last is { IsAlive: true })
        {
            log("Windows has still not answered an earlier request");
            return false;
        }
        bool ok = false;
        string? error = null;
        _last = new Thread(() =>
        {
            try { ok = work(); }
            catch (Exception e) { error = e.Message; }   // uncaught on this thread, it would end the app
        }) { IsBackground = true };
        _last.SetApartmentState(ApartmentState.STA);
        _last.Start();
        if (!_last.Join(limit))
        {
            log($"no answer from Windows within {limit.TotalSeconds:0.#} s");
            return false;
        }
        if (error != null) log(error);
        return ok;
    }
}
