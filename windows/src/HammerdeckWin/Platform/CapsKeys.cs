namespace HammerdeckWin.Platform;

/// <summary>
/// What a held Caps Lock does to the keys pressed with it, the rules of CapsHyperTap.swift: held,
/// it is a modifier for them; tapped twice quickly, it is the normal Caps Lock; tapped once,
/// nothing.
/// </summary>
/// <param name="isDown">Whether Windows has a key as pressed, without the event being decided.</param>
internal sealed class CapsKeys(Func<int, bool> isDown)
{
    public enum Answer
    {
        /// <summary>None of our business.</summary>
        Pass,
        /// <summary>Nobody else gets it.</summary>
        Swallow,
        /// <summary>Swallow it, and act on it as Hyper and this key.</summary>
        Press,
        /// <summary>The same, for a key that is being held.</summary>
        Repeat,
        /// <summary>Swallow it, and switch the real Caps Lock.</summary>
        Lock,
    }

    internal const int CapsLock = 0x14;
    private const uint TapMs = 250, DoubleTapMs = 300;

    private readonly object _lock = new();   // the hook has its own thread
    private readonly HashSet<int> _taken = new();   // pressed with Caps Lock and not up yet
    private bool _held, _used;
    private uint _downAt;
    private uint? _tapAt;

    /// <param name="time">Milliseconds, as Windows stamps the event; it wraps around.</param>
    public Answer Decide(int key, bool down, uint time)
    {
        lock (_lock)
        {
            if (key == CapsLock) return down ? CapsDown(time) : CapsUp(time);
            if (!down) return _taken.Remove(key) ? Answer.Swallow : Answer.Pass;
            _tapAt = null;
            // Let go of Caps Lock first and the key still repeats: not a letter to type.
            if (_taken.Contains(key)) return _held ? Answer.Repeat : Answer.Swallow;
            if (!_held) return Answer.Pass;
            _used = true;
            // Shift, Ctrl, Alt and Win add themselves. A key that was down before Caps Lock repeats.
            if (key is >= 0xA0 and <= 0xA5 or >= 0x10 and <= 0x12 or 0x5B or 0x5C || isDown(key)) return Answer.Pass;
            _taken.Add(key);
            return Answer.Press;
        }
    }

    private Answer CapsDown(uint time)
    {
        if (_held) return Answer.Swallow;   // it repeats
        (_held, _used, _downAt) = (true, false, time);
        return Answer.Swallow;
    }

    private Answer CapsUp(uint time)
    {
        if (!_held) return Answer.Pass;   // pressed before we were there
        _held = false;
        if (_used || time - _downAt >= TapMs) _tapAt = null;
        else if (_tapAt is uint first && time - first < DoubleTapMs)
        {
            _tapAt = null;
            return Answer.Lock;
        }
        else _tapAt = time;
        return Answer.Swallow;
    }

    /// <summary>It was taken from Windows, which therefore does not have it as pressed.</summary>
    public bool Holds(int key)
    {
        lock (_lock) return _taken.Contains(key);
    }

    /// <summary>Keys may come up unseen from here on. A Caps Lock that stayed down for us would
    /// turn all typing into shortcuts.</summary>
    public void Reset()
    {
        lock (_lock)
        {
            _held = false;
            _tapAt = null;
            _taken.Clear();
        }
    }
}
