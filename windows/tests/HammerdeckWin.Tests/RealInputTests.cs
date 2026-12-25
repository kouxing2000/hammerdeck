using System.Runtime.InteropServices;
using System.Windows.Forms;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

/// <summary>
/// The real clipboard and shortcut code. The clipboard belongs to a window station, so these run
/// in one of their own and leave the user's clipboard alone. That switches the whole process,
/// hence not in parallel with anything.
/// </summary>
[CollectionDefinition(nameof(RealInputTests), DisableParallelization = true)]
[Collection(nameof(RealInputTests))]
public class RealInputTests
{
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowStation(string? name, uint flags, uint access, IntPtr security);
    [DllImport("user32.dll")] private static extern IntPtr GetProcessWindowStation();
    [DllImport("user32.dll", SetLastError = true)] private static extern bool SetProcessWindowStation(IntPtr station);
    [DllImport("user32.dll")] private static extern bool CloseWindowStation(IntPtr station);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr mode, uint flags, uint access, IntPtr security);
    [DllImport("user32.dll", SetLastError = true)] private static extern bool SetThreadDesktop(IntPtr desktop);
    [DllImport("user32.dll")] private static extern IntPtr GetThreadDesktop(uint thread);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();

    private sealed class Window : NativeWindow
    {
        public Window() => CreateHandle(new CreateParams());
    }

    private static void OnOwnClipboard(Action<WindowsClipboard> test)
    {
        Exception? failed = null;
        // Not an STA thread: that one has a hidden window from the start and must stay on its desktop.
        var thread = new Thread(() =>
        {
            var before = GetProcessWindowStation();
            var station = CreateWindowStation(null, 0, 0x37F /* all access */, IntPtr.Zero);
            try
            {
                Assert.True(station != IntPtr.Zero && SetProcessWindowStation(station), "no window station of our own");
                Assert.True(SetThreadDesktop(CreateDesktop("test", 0, 0, 0, 0x1FF /* all access */, 0)));
                var window = new Window();
                test(new WindowsClipboard(window.Handle));
                window.DestroyHandle();
            }
            catch (Exception e) { failed = e; }
            finally { SetProcessWindowStation(before); CloseWindowStation(station); }
        });
        thread.Start();
        thread.Join();
        if (failed != null) throw new Xunit.Sdk.XunitException(failed.ToString());
    }

    [Fact]
    public void Text_comes_back_as_it_was_written() => OnOwnClipboard(clipboard =>
    {
        Win32.OpenClipboard(IntPtr.Zero);
        Win32.EmptyClipboard();
        Win32.CloseClipboard();
        Assert.Null(clipboard.ReadText());
        foreach (var text in new[] { "é 😀\r\n\tb", "", new string('x', 100_000) })
        {
            long before = clipboard.Version;
            clipboard.WriteText(text, secret: false);
            long written = clipboard.Version;
            Assert.NotEqual(before, written);
            Assert.Equal(text, clipboard.ReadText());
            Assert.False(clipboard.Secret);
            Assert.Equal(written, clipboard.Version);   // reading is not a change
        }
    });

    [Fact]
    public void A_secret_is_marked_for_the_history_the_cloud_and_other_tools() => OnOwnClipboard(clipboard =>
    {
        clipboard.WriteText("pw", secret: true);
        Assert.True(clipboard.Secret);
        Assert.Equal("pw", clipboard.ReadText());
        foreach (var mark in new[] { "ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard" })
            Assert.True(Win32.IsClipboardFormatAvailable(Win32.RegisterClipboardFormat(mark)), mark);
        clipboard.WriteText("text", secret: false);
        Assert.False(clipboard.Secret);
    });

    // As Excel has it: the text is made when somebody asks for it, here by a program that is busy.
    [Fact]
    public void A_program_that_does_not_answer_is_not_waited_for() => OnOwnClipboard(clipboard =>
    {
        using var copied = new ManualResetEventSlim();
        using var done = new ManualResetEventSlim();
        var desktop = GetThreadDesktop(GetCurrentThreadId());
        var busy = new Thread(() =>
        {
            SetThreadDesktop(desktop);
            var window = new Window();
            Win32.OpenClipboard(window.Handle);
            Win32.EmptyClipboard();
            Win32.SetClipboardData(Win32.CF_UNICODETEXT, IntPtr.Zero);
            Win32.CloseClipboard();
            copied.Set();
            done.Wait();
            window.DestroyHandle();
        });
        busy.Start();
        copied.Wait();
        try
        {
            var watch = System.Diagnostics.Stopwatch.StartNew();
            Assert.Contains("does not respond", Assert.Throws<InvalidOperationException>(() => clipboard.ReadText()).Message);
            Assert.Contains("does not respond", Assert.Throws<InvalidOperationException>(() => clipboard.WriteText("x", secret: false)).Message);
            Assert.InRange(watch.Elapsed.TotalSeconds, 0, 4);   // Windows itself waits 30 s and 5 s
        }
        finally
        {
            done.Set();
            busy.Join();
        }
    });

    [Fact]
    public void Our_own_windows_can_be_typed_into()
    {
        using var keyboard = new WindowsKeyboard(_ => { });
        Assert.True(keyboard.CanReach(keyboard.Handle));
    }

    // On the real desktop, for a moment, with a key no keyboard has.
    [Fact]
    public void A_shortcut_belongs_to_one_program_until_it_is_given_back()
    {
        const Modifiers all = Modifiers.Win | Modifiers.Ctrl | Modifiers.Alt | Modifiers.Shift;
        const int f20 = 0x83;
        using var one = new WindowsKeyboard(_ => { });
        using var other = new WindowsKeyboard(_ => { });
        int pressed = 0;
        var shortcut = one.Register(all, f20, () => pressed++);
        Assert.Contains("Hammerdeck already", Assert.Throws<InvalidOperationException>(() => one.Register(all, f20, () => { })).Message);
        Assert.Contains("another program", Assert.Throws<InvalidOperationException>(() => other.Register(all, f20, () => { })).Message);

        SendMessage(one.Handle, Win32.WM_HOTKEY, 1, 0);
        Assert.Equal(1, pressed);
        shortcut.Dispose();
        SendMessage(one.Handle, Win32.WM_HOTKEY, 1, 0);   // was still in the queue
        Assert.Equal(1, pressed);
        other.Register(all, f20, () => { }).Dispose();
    }

    [DllImport("user32.dll")] private static extern IntPtr SendMessage(IntPtr window, int message, IntPtr w, IntPtr l);
}
