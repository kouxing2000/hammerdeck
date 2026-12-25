using HammerdeckWin.Platform;

namespace HammerdeckWin.Bridge;

/// <summary>
/// Shortcuts in steps ("Ctrl+Shift+A, then B"), the twin of ChordCenter.swift. The first step is
/// a normal shortcut, shared by every chord that starts with it. Pressing it takes over the keys
/// that can come next, and Esc, until one is pressed or the time is up.
/// </summary>
internal sealed class Chords(IKeyboard keyboard, IScheduler scheduler, IPanelHost panels, IHostLog log)
{
    internal const double TimeoutSeconds = 2.1, HintSeconds = 0.35;
    private const int Escape = 0x1B;

    private sealed record Chord(IReadOnlyList<string> Follows, IReadOnlyList<int> Keys, string Label, Action Fire);

    private sealed record Prefix(Modifiers Modifiers, int Key, string Text)
    {
        public readonly List<Chord> Chords = new();
        public IDisposable? Shortcut;
    }

    private readonly Dictionary<(Modifiers, int), Prefix> _prefixes = new();

    // While one is under way:
    private Prefix? _armed;
    private List<Chord> _open = new();   // those the keys so far fit
    private int _step;
    private readonly List<IDisposable> _held = new();   // the keys taken over, the time limit
    private IDisposable? _hint;                         // the panel, or the wait for it
    private bool _hintShown;

    public IDisposable Bind(Modifiers modifiers, string key, IReadOnlyList<string> follows, string label, Action fire)
    {
        int first = KeyNames.ParseKey(key);
        if (follows.Count == 0) throw new ArgumentException("a chord needs a second key");
        var chord = new Chord(follows, follows.Select(KeyNames.ParseKey).ToList(), label, fire);
        if (chord.Keys.Contains(Escape)) throw new ArgumentException("Esc cancels a chord, so it cannot be part of one");

        if (!_prefixes.TryGetValue((modifiers, first), out var prefix))
        {
            prefix = new Prefix(modifiers, first, KeyNames.Text(modifiers, key));
            try { prefix.Shortcut = keyboard.Register(modifiers, first, () => PrefixPressed(prefix)); }
            catch (InvalidOperationException e) { throw new InvalidOperationException(Native.ShortcutRefused(modifiers, key, e.Message)); }
            _prefixes[(modifiers, first)] = prefix;
        }
        foreach (var existing in prefix.Chords)
        {
            int common = Math.Min(existing.Keys.Count, chord.Keys.Count);
            if (existing.Keys.Take(common).SequenceEqual(chord.Keys.Take(common)))
                throw new InvalidOperationException(Native.ShortcutRefused(modifiers, key,
                    "because of a duplicate or overlapping shortcut sequence, so choose a different one"));
        }
        prefix.Chords.Add(chord);
        return new Disposer(() =>
        {
            prefix.Chords.Remove(chord);
            if (_armed == prefix) Disarm();   // it may be among those still open
            if (prefix.Chords.Count > 0) return;
            prefix.Shortcut?.Dispose();
            _prefixes.Remove((modifiers, first));
        });
    }

    // Pressed again while armed, it is the next key if that is what a chord asks for
    // (Ctrl+Shift+A, then A, without letting go in between).
    private void PrefixPressed(Prefix prefix)
    {
        if (_armed == prefix && _open.Any(c => c.Keys[_step] == prefix.Key))
        {
            Advance(prefix.Key);
            return;
        }
        Disarm();
        _armed = prefix;
        _open = prefix.Chords.ToList();
        TakeKeys();
    }

    private void TakeKeys()
    {
        foreach (var (key, name) in _open.Select(c => (c.Keys[_step], c.Follows[_step])).DistinctBy(k => k.Item1))
        {
            if (!Take(Modifiers.None, key, () => Advance(key)))
                log.Log($"chord {_armed!.Text}: {KeyNames.KeyText(name)} is taken by another program, so this step cannot be finished");
            // The modifiers of the first step are often still down.
            if (_armed!.Modifiers != Modifiers.None && key != _armed.Key) Take(_armed.Modifiers, key, () => Advance(key));
        }
        Take(Modifiers.None, Escape, Disarm);
        _held.Add(scheduler.After(TimeoutSeconds, Disarm));
        if (_hintShown) ShowHint();
        else _hint ??= scheduler.After(HintSeconds, ShowHint);
    }

    private bool Take(Modifiers modifiers, int key, Action pressed)
    {
        try { _held.Add(keyboard.Register(modifiers, key, pressed)); return true; }
        catch (InvalidOperationException) { return false; }
    }

    private void Advance(int key)
    {
        ReleaseKeys();
        _open = _open.Where(c => c.Keys[_step] == key).ToList();
        _step++;
        if (_open.FirstOrDefault(c => c.Keys.Count == _step) is { } done)
        {
            Disarm();
            done.Fire();
        }
        else TakeKeys();
    }

    private void ShowHint()
    {
        _hint?.Dispose();
        _hintShown = true;
        // A key that finishes a chord shows what it does, one that leads further "...".
        var rows = _open.GroupBy(c => c.Keys[_step]).Select(g => (Key: KeyNames.KeyText(g.First().Follows[_step]),
            What: g.FirstOrDefault(c => c.Keys.Count == _step + 1)?.Label ?? "...")).OrderBy(r => r.Key, StringComparer.Ordinal);
        _hint = panels.ShowKeyHint(_armed!.Text + " ...", string.Join("\n", rows.Select(r => $"{r.Key}   {r.What}")));
    }

    private void ReleaseKeys()
    {
        foreach (var h in _held) h.Dispose();
        _held.Clear();
    }

    private void Disarm()
    {
        ReleaseKeys();
        _hint?.Dispose();
        _hint = null;
        _hintShown = false;
        _armed = null;
        _open = new();
        _step = 0;
    }
}
