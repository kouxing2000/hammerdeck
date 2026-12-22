using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

public class PresenceTests
{
    private readonly List<string> _events = new();
    private readonly PresenceTracker _p;

    public PresenceTests() => _p = new PresenceTracker(_events.Add);

    [Fact]
    public void Display_off_and_suspend_are_one_sleep()
    {
        _p.DisplayOff();
        _p.Suspending();
        _p.DisplayOn();
        _p.ResumedByUser();
        Assert.Equal(["sleep", "wake"], _events);
    }

    [Fact]
    public void The_display_lighting_up_at_the_lock_screen_is_not_a_wake()
    {
        _p.Locked();
        _p.DisplayOff();
        _p.DisplayOn();      // a bumped mouse, nobody signs in
        _p.DisplayOff();
        _p.DisplayOn();
        Assert.Equal(["screenLock", "sleep"], _events);
        _p.Unlocked();
        Assert.Equal(["screenLock", "sleep", "wake", "screenUnlock"], _events);
    }

    [Fact]
    public void Sleep_chosen_with_the_display_on_wakes_only_when_someone_is_there()
    {
        _p.Suspending();     // then an unattended resume: no display-on, no PBT_APMRESUMESUSPEND
        Assert.Equal(["sleep"], _events);
        _p.ResumedByUser();
        Assert.Equal(["sleep", "wake"], _events);
    }

    [Fact]
    public void Unlocking_wakes_even_if_the_display_notification_was_missed()
    {
        _p.Suspending();
        _p.Locked();
        _p.Unlocked();
        Assert.Equal(["sleep", "screenLock", "wake", "screenUnlock"], _events);
    }

    [Fact]
    public void A_plain_lock_and_unlock_is_no_sleep()
    {
        _p.Locked();
        _p.Unlocked();
        Assert.Equal(["screenLock", "screenUnlock"], _events);
    }
}
