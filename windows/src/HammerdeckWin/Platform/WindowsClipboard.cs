using System.ComponentModel;
using System.Runtime.InteropServices;

namespace HammerdeckWin.Platform;

/// <summary>The Windows clipboard, text only.</summary>
/// <param name="owner">Any window of ours: Windows takes no contents from a program without one.</param>
internal sealed class WindowsClipboard(IntPtr owner) : IClipboard
{
    // What password managers put next to a secret. The first keeps it from every clipboard
    // watcher, the other two (a number, 0 for no) from the history (Win+V) and the cloud.
    private static readonly uint NotForWatchers = Win32.RegisterClipboardFormat("ExcludeClipboardContentFromMonitorProcessing");
    private static readonly uint InHistory = Win32.RegisterClipboardFormat("CanIncludeInClipboardHistory");
    private static readonly uint InCloud = Win32.RegisterClipboardFormat("CanUploadToCloudClipboard");
    private static readonly uint NotForViewers = Win32.RegisterClipboardFormat("Clipboard Viewer Ignore");

    private const uint AnswerMs = 1000;

    public long Version => Win32.GetClipboardSequenceNumber();

    public bool Secret => Win32.IsClipboardFormatAvailable(NotForWatchers) || Win32.IsClipboardFormatAvailable(NotForViewers)
        || Excluded(InHistory) || Excluded(InCloud);

    private bool Excluded(uint format) => Win32.IsClipboardFormatAvailable(format)
        && Open(() => Read(format) is { Length: >= 4 } no && BitConverter.ToInt32(no) == 0);

    public string? ReadText() => Open(() =>
    {
        if (!Win32.IsClipboardFormatAvailable(Win32.CF_UNICODETEXT)) return null;
        var bytes = Read(Win32.CF_UNICODETEXT) ?? throw new InvalidOperationException("the program the text comes from did not supply it");
        var text = MemoryMarshal.Cast<byte, char>(bytes);
        int end = text.IndexOf('\0');
        return new string(end < 0 ? text : text[..end]);
    });

    public long WriteText(string text, bool secret)
    {
        Open(() =>
        {
            if (!Win32.EmptyClipboard()) throw new Win32Exception();
            // The marks first: if one is refused, the secret is not there yet.
            if (secret)
            {
                Put(NotForWatchers, new byte[4]);
                Put(NotForViewers, new byte[4]);
                Put(InHistory, new byte[4]);
                Put(InCloud, new byte[4]);
            }
            Put(Win32.CF_UNICODETEXT, MemoryMarshal.AsBytes((text + '\0').AsSpan()).ToArray());
            return true;
        });
        // CloseClipboard itself can advance the sequence. Read it first, then check
        // ownership so a copy by another app cannot be taken for this write.
        long written = Version;
        return Win32.GetClipboardOwner() == owner ? written : -1;
    }

    // One program at a time may have it open, and clipboard tools open it after every copy.
    private T Open<T>(Func<T> use)
    {
        RequireAnswer();
        for (int attempt = 1; !Win32.OpenClipboard(owner); attempt++)
        {
            if (attempt == 15) throw new InvalidOperationException("another program is using it");
            Thread.Sleep(20);
        }
        try { return use(); }
        finally { Win32.CloseClipboard(); }
    }

    // Many programs supply what was copied only when somebody reads it, and are told when it is
    // replaced. Windows waits up to 30 s for one that is busy, and all of Hammerdeck with it.
    private static void RequireAnswer()
    {
        var from = Win32.GetClipboardOwner();
        if (from == IntPtr.Zero || Win32.SendMessageTimeout(from, 0 /* WM_NULL */, 0, 0,
            Win32.SMTO_BLOCK | Win32.SMTO_ABORTIFHUNG, AnswerMs, out _) != IntPtr.Zero) return;
        // Gone meanwhile, or it runs as administrator and may not be asked: neither says it is busy.
        if (Marshal.GetLastPInvokeError() is Win32.ERROR_INVALID_WINDOW_HANDLE or Win32.ERROR_ACCESS_DENIED) return;
        throw new InvalidOperationException("the program that was copied from does not respond");
    }

    private static byte[]? Read(uint format)
    {
        var handle = Win32.GetClipboardData(format);
        if (handle == IntPtr.Zero) return null;
        var from = Win32.GlobalLock(handle);
        if (from == IntPtr.Zero) return null;
        try
        {
            var bytes = new byte[(int)Win32.GlobalSize(handle)];
            Marshal.Copy(from, bytes, 0, bytes.Length);
            return bytes;
        }
        finally { Win32.GlobalUnlock(handle); }
    }

    private static void Put(uint format, byte[] bytes)
    {
        var handle = Win32.GlobalAlloc(Win32.GMEM_MOVEABLE, (nuint)bytes.Length);
        if (handle == IntPtr.Zero) throw new OutOfMemoryException();
        Marshal.Copy(bytes, 0, Win32.GlobalLock(handle), bytes.Length);
        Win32.GlobalUnlock(handle);
        if (Win32.SetClipboardData(format, handle) != IntPtr.Zero) return;   // Windows owns the memory now
        var error = new Win32Exception();
        Win32.GlobalFree(handle);
        throw error;
    }
}
