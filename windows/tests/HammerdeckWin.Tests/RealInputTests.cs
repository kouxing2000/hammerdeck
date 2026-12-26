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

    private static IntPtr NewStation(string? name) => CreateWindowStation(name, 0, 0x37F /* all access */, IntPtr.Zero);

    private static void OnOwnClipboard(Action<WindowsClipboard> test)
    {
        Exception? failed = null;
        // Not an STA thread: that one has a hidden window from the start and must stay on its desktop.
        var thread = new Thread(() =>
        {
            var before = GetProcessWindowStation();
            // Windows lets only administrators name one; everybody else gets the one of their logon session.
            var station = NewStation($"HammerdeckTest-{Guid.NewGuid():N}");
            if (station == IntPtr.Zero) station = NewStation(null);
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
            long written = clipboard.WriteText(text, secret: false);
            Assert.Equal(written, clipboard.Version);
            Assert.NotEqual(before, written);
            Assert.Equal(text, clipboard.ReadText());
            Assert.False(clipboard.Secret);
            Assert.Equal(written, clipboard.Version);   // reading is not a change
        }
    });

    [Fact]
    public void A_secret_is_marked_for_the_history_the_cloud_and_other_tools() => OnOwnClipboard(clipboard =>
    {
        long written = clipboard.WriteText("pw", secret: true);
        Assert.Equal(written, clipboard.Version);
        Assert.True(clipboard.Secret);
        Assert.Equal("pw", clipboard.ReadText());
        foreach (var mark in new[] { "ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory",
            "CanUploadToCloudClipboard", "Clipboard Viewer Ignore" })
            Assert.True(Win32.IsClipboardFormatAvailable(Win32.RegisterClipboardFormat(mark)), mark);
        clipboard.WriteText("text", secret: false);
        Assert.False(clipboard.Secret);
    });

    [Fact]
    public void Text_excluded_from_cloud_upload_is_a_secret() => OnOwnClipboard(clipboard =>
    {
        clipboard.WriteText("text", secret: false);
        Assert.False(clipboard.Secret);
        Assert.True(Win32.OpenClipboard(Win32.GetClipboardOwner()));
        try
        {
            var data = Win32.GlobalAlloc(Win32.GMEM_MOVEABLE, sizeof(int));
            Assert.NotEqual(IntPtr.Zero, data);
            try
            {
                var bytes = Win32.GlobalLock(data);
                Assert.NotEqual(IntPtr.Zero, bytes);
                Marshal.WriteInt32(bytes, 0);
                Win32.GlobalUnlock(data);
                var cloud = Win32.RegisterClipboardFormat("CanUploadToCloudClipboard");
                Assert.NotEqual(IntPtr.Zero, Win32.SetClipboardData(cloud, data));
                data = IntPtr.Zero;   // Windows owns the memory now
            }
            finally { if (data != IntPtr.Zero) Win32.GlobalFree(data); }
        }
        finally { Win32.CloseClipboard(); }

        Assert.True(clipboard.Secret);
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

    [Fact]
    public void A_key_pressed_with_caps_lock_runs_our_shortcut()
    {
        const int f20 = 0x83;
        using var keyboard = new WindowsKeyboard(_ => { });
        int pressed = 0;
        using var shortcut = keyboard.Register(KeyNames.Hyper, f20, () => pressed++);
        SendMessage(keyboard.Handle, CapsHook.WM_CAPS_KEY, f20, 0);
        SendMessage(keyboard.Handle, CapsHook.WM_CAPS_KEY, f20, 1);   // held down
        Assert.Equal(1, pressed);
    }

    private sealed class Inbox : NativeWindow
    {
        public readonly List<(int Message, int Key, int Repeats)> Got = new();
        public Inbox() => CreateHandle(new CreateParams { Parent = Win32.HWND_MESSAGE });
        protected override void WndProc(ref Message m)
        {
            if (m.Msg is CapsHook.WM_CAPS_KEY or CapsHook.WM_CAPS_LOCK) Got.Add((m.Msg, (int)m.WParam, (int)m.LParam));
            else base.WndProc(ref m);
        }
    }

    // The real hook, in place for a moment, given key events that nobody pressed.
    [Fact]
    public void The_hook_takes_caps_lock_and_the_keys_with_it()
    {
        var inbox = new Inbox();
        using (var hook = new CapsHook(inbox.Handle, _ => true))
        {
            const uint up = Win32.LLKHF_UP, sent = Win32.LLKHF_INJECTED;
            bool Taken(uint key, uint flags, uint time)
            {
                var data = Marshal.AllocHGlobal(Marshal.SizeOf<Win32.KBDLLHOOKSTRUCT>());
                Marshal.StructureToPtr(new Win32.KBDLLHOOKSTRUCT { vkCode = key, flags = flags, time = time }, data, false);
                try { return hook.OnKey(0, 0, data) != 0; }
                finally { Marshal.FreeHGlobal(data); }
            }
            Assert.False(Taken(0x83, 0, 0));
            Assert.True(Taken(CapsKeys.CapsLock, 0, 10));
            Assert.True(Taken(0x83, 0, 20));
            Assert.True(hook.Holds(0x83));
            Assert.True(Taken(0x83, 0, 60));
            Assert.False(Taken(0x82, sent, 70));   // typed by a program, for example by us
            Assert.True(Taken(0x83, up, 80));
            Assert.True(Taken(CapsKeys.CapsLock, up, 90));
            foreach (var (flags, time) in new[] { (0u, 1000u), (up, 1050u), (0u, 1150u), (up, 1200u) }) Assert.True(Taken(CapsKeys.CapsLock, flags, time));
            Assert.False(Taken(CapsKeys.CapsLock, sent, 1210));   // the lock we then press ourselves
        }
        Application.DoEvents();
        inbox.DestroyHandle();
        Assert.Equal([(CapsHook.WM_CAPS_KEY, 0x83, 0), (CapsHook.WM_CAPS_KEY, 0x83, 1), (CapsHook.WM_CAPS_LOCK, 0, 0)], inbox.Got);
    }

    // The same for the hook that records a new shortcut.
    [Fact]
    public void The_recorder_keeps_the_keys_and_tells_later()
    {
        var scheduler = new ManualScheduler();
        var got = new List<string>();
        var recorder = new ShortcutRecorder(scheduler, () => false,
            (held, key) => got.Add($"{held} {key:X}"), (held, key) => got.Add($"done {held} {key:X}"));
        const uint up = Win32.LLKHF_UP;
        bool Taken(uint key, uint flags)
        {
            var data = Marshal.AllocHGlobal(Marshal.SizeOf<Win32.KBDLLHOOKSTRUCT>());
            Marshal.StructureToPtr(new Win32.KBDLLHOOKSTRUCT { vkCode = key, flags = flags }, data, false);
            try { return recorder.OnKey(0, 0, data) != 0; }
            finally { Marshal.FreeHGlobal(data); }
        }
        using (recorder)
        {
            Assert.True(Taken(0xA4, 0) && Taken(0x83, 0) && Taken(0x83, up) && Taken(0xA4, up));
            Assert.False(Taken(0x82, up));       // went down before we were here
            Assert.Empty(got);
            scheduler.Drain();
            Assert.Equal(["Alt 0", "Alt 83", "done Alt 83", "None 0"], got);
            Assert.True(Taken(0x83, 0));
        }
        scheduler.Drain();
        Assert.Equal(4, got.Count);              // nothing after the end
        Assert.False(Taken(0x83, up));
    }

    [DllImport("user32.dll")] private static extern IntPtr SendMessage(IntPtr window, int message, IntPtr w, IntPtr l);
}
