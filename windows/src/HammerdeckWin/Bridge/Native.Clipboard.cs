namespace HammerdeckWin.Bridge;

// The clipboard (macOS: Native+Storage.swift).
public sealed partial class Native
{
    private void InstallClipboard(Dictionary<string, NativeImpl> b)
    {
        var clipboard = _platform.Clipboard;
        b["pasteboard_read"] = _ => UseClipboard(clipboard.ReadText);
        b["pasteboard_write"] = a => UseClipboard<object?>(() => { clipboard.WriteText(a.Str(0), secret: false); return null; });
        b["pasteboard_write_concealed"] = a => UseClipboard<object?>(() => { clipboard.WriteText(a.Str(0), secret: true); return null; });
        // nil when it changed while we looked: the two answers could be about different contents.
        b["pasteboard_info"] = _ => UseClipboard<object?>(() =>
        {
            long version = clipboard.Version;
            bool secret = clipboard.Secret;
            if (clipboard.Version != version) return null;
            return new Dictionary<string, object?> { ["change"] = version, ["concealed"] = secret };
        });
        b["focused_window_wid"] = _ => _platform.FocusedWindow();
    }

    // The shared Lua only logs a failed action. Unsaid, the old text would be pasted as the new password.
    private T UseClipboard<T>(Func<T> use)
    {
        try { return use(); }
        catch (Exception e)
        {
            _panels.Alert($"The clipboard cannot be used right now: {e.Message.TrimEnd('.')}.");
            throw;
        }
    }
}
