using System.ComponentModel;
using System.Diagnostics;

namespace HammerdeckWin.Platform;

/// <summary>Hammerdeck.exe --quit: end the copy that runs in this session the way its own
/// Quit does, so the open usage session is saved. install.ps1 uses it.</summary>
internal static class RunningCopy
{
    public const string WindowTitle = "Hammerdeck.SystemEvents";
    public const int WM_QUIT_PLEASE = 0x8001;   // WM_APP + 1

    /// <summary>True when none runs (any more).</summary>
    public static bool Quit()
    {
        var window = Win32.FindWindow(null, WindowTitle);
        if (window == IntPtr.Zero) return true;
        Win32.GetWindowThreadProcessId(window, out var pid);
        try
        {
            using var running = Process.GetProcessById((int)pid);
            return Win32.PostMessage(window, WM_QUIT_PLEASE, IntPtr.Zero, IntPtr.Zero) && running.WaitForExit(10_000);
        }
        catch (ArgumentException) { return true; }   // it has just ended
        catch (Win32Exception) { return false; }     // it runs as administrator
    }
}
