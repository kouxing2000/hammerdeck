namespace HammerdeckWin.Platform;

/// <summary>
/// Folds the display, suspend and lock notifications into the events features see:
/// "sleep"/"wake" as one pair of edges, and "screenLock"/"screenUnlock".
/// </summary>
/// <remarks>
/// "sleep" follows the DISPLAY as well as suspend: on Modern Standby machines the
/// screen turns off and the system idles without ever sending PBT_APMSUSPEND.
/// "wake" means somebody is back, so two things that look like one are not:
/// the PC resuming by itself (maintenance, with the display off), and the display
/// lighting up at the lock screen, which holds "wake" back until the unlock.
/// </remarks>
internal sealed class PresenceTracker(Action<string> emit)
{
    private bool _dark;     // display off or suspended
    private bool _locked;
    private bool _asleep;   // "sleep" reported, its "wake" not yet

    public void DisplayOff() { _dark = true; Update(); }

    public void DisplayOn() { _dark = false; Update(); }

    /// <summary>The display goes with it, whether or not Windows says so separately.</summary>
    public void Suspending() => DisplayOff();

    /// <summary>PBT_APMRESUMESUSPEND: resumed AND a user is there.</summary>
    public void ResumedByUser() => DisplayOn();

    public void Locked()
    {
        _locked = true;
        emit("screenLock");
    }

    public void Unlocked()
    {
        _locked = false;
        DisplayOn();        // nobody unlocks a dark screen: a missed display-on must not strand us asleep
        emit("screenUnlock");
    }

    private void Update()
    {
        bool asleep = _dark || (_asleep && _locked);
        if (asleep == _asleep) return;
        _asleep = asleep;
        emit(asleep ? "sleep" : "wake");
    }
}
