using System.ComponentModel;
using System.Diagnostics;
using Microsoft.Win32;

namespace HammerdeckWin.Platform;

// Lock, screensaver, sleep. `window` is any window of ours that passes messages on to
// DefWindowProc.
internal static class Power
{
    public static bool Lock(Action<string> log)
    {
        if (Win32.LockWorkStation()) return true;
        log($"lock: Windows refused: {new Win32Exception().Message}");
        return false;
    }

    public static void StartScreensaver(IntPtr window, Action<string> log)
    {
        // The one the user chose: started by Windows, so its "show the sign-in screen on
        // resume" setting holds.
        using (var desktop = Registry.CurrentUser.OpenSubKey(@"Control Panel\Desktop"))
        {
            if (desktop?.GetValue("SCRNSAVE.EXE") is string chosen && chosen.Length > 0)
            {
                Win32.PostMessage(window, Win32.WM_SYSCOMMAND, new IntPtr(Win32.SC_SCREENSAVE), IntPtr.Zero);
                return;
            }
        }
        // Windows ships with none chosen, and then the message above does nothing at all.
        // The blank one is always there.
        var blank = Path.Combine(Environment.SystemDirectory, "scrnsave.scr");
        try { Process.Start(new ProcessStartInfo(blank, "/s") { UseShellExecute = false })?.Dispose(); }
        catch (Exception e) when (e is Win32Exception or IOException) { log($"screensaver: {blank}: {e.Message}"); }
    }

    // On another thread: the call returns only after the PC has woken up again. Made on
    // the UI thread it would keep our own window from getting the suspend notification,
    // and with it every feature's "sleep".
    public static void Sleep(Action<string> log) => Task.Run(() =>
    {
        if (!Win32.SetSuspendState(hibernate: false, forceCritical: false, disableWakeEvent: false))
            log($"sleep: Windows refused: {new Win32Exception().Message}");
    });
}
