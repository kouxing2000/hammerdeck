using HammerdeckWin.Platform;

namespace HammerdeckWin.Bridge;

// Notifications, the banner and the choice dialog (macOS: Native+Panels.swift).
public sealed partial class Native
{
    private void InstallPanels(Dictionary<string, NativeImpl> b)
    {
        b["notify"] = a => { _panels.Notify(a.OptStr(0) ?? "", a.OptStr(1) ?? ""); return null; };
        b["alert"] = a => { _panels.Alert(a.OptStr(0) ?? ""); return null; };

        // The optional screen rect (args 2-5) comes from screen_frames, which no feature
        // on Windows reaches yet; the banner goes to the screen in use.
        b["banner_show"] = a => Track(_panels.ShowBanner(a.OptStr(0) ?? ""));
        b["banner_set_text"] = a =>
        {
            if (_resources.TryGetValue(a.Int(0), out var r) && r is IBanner banner) banner.SetText(a.OptStr(1) ?? "");
            return null;
        };

        b["ask_choice"] = AskChoice;
        // Closed without a choice, WITH the callback. stop(id) closes it without.
        b["ask_choice_dismiss"] = a =>
        {
            if (_resources.TryGetValue(a.Int(0), out var r) && r is ChoiceDialog dialog) dialog.Finish(null);
            return null;
        };
    }

    // ask_choice(title, infos, { { text, image } }, fn): fn(1-based index | nil), once.
    private object? AskChoice(NativeArgs a)
    {
        var infos = List(a[1]).OfType<string>().ToList();
        var items = List(a[2]).OfType<IReadOnlyDictionary<string, object?>>()
            .Select(i => new ChoiceItem(i.GetValueOrDefault("text") as string ?? "", i.GetValueOrDefault("image") as string))
            .ToList();
        var fn = a.Fn(3);
        long id = 0;
        var dialog = new ChoiceDialog(fn, () => _resources.Remove(id));
        id = Track(dialog);
        dialog.Window = _panels.AskChoice(a.OptStr(0) ?? "", infos, items, dialog.Finish);
        return id;
    }

    // An empty Lua table arrives as an empty map.
    private static List<object?> List(object? v) => v as List<object?> ?? [];

    private sealed class ChoiceDialog(LuaCallback fn, Action forget) : IDisposable
    {
        private bool _done;

        public IDisposable? Window { get; set; }

        public void Finish(int? index)
        {
            if (_done) return;
            _done = true;
            forget();
            Window?.Dispose();
            fn.Invoke(index is int i ? (object)(long)(i + 1) : null);
            fn.Dispose();
        }

        public void Dispose()
        {
            if (_done) return;
            _done = true;
            Window?.Dispose();
            fn.Dispose();
        }
    }
}
