using HammerdeckWin.Platform;
using static HammerdeckWin.Platform.CapsKeys;

namespace HammerdeckWin.Tests;

public class CapsKeysTests
{
    private const int P = 'P', D = 'D', LeftShift = 0xA0;

    private readonly HashSet<int> _down = new();   // as Windows sees it
    private readonly CapsKeys _keys;
    private uint _time = uint.MaxValue - 100;      // the clock wraps around while the tests run

    public CapsKeysTests() => _keys = new CapsKeys(_down.Contains);

    private Answer Down(int key, uint after = 20) => _keys.Decide(key, true, _time += after);
    private Answer Up(int key, uint after = 20) => _keys.Decide(key, false, _time += after);

    private Answer Tap(uint pause = 20, uint length = 50)
    {
        Assert.Equal(Answer.Swallow, Down(CapsLock, pause));
        return Up(CapsLock, length);
    }

    [Fact]
    public void Keys_pressed_with_it_are_taken_until_they_come_up()
    {
        Assert.Equal(Answer.Pass, Down(P));
        Assert.Equal(Answer.Pass, Up(P));

        Assert.Equal(Answer.Swallow, Down(CapsLock));
        Assert.Equal(Answer.Swallow, Down(CapsLock));   // it repeats
        Assert.Equal(Answer.Press, Down(P));
        Assert.Equal(Answer.Repeat, Down(P));
        Assert.True(_keys.Holds(P));
        Assert.Equal(Answer.Swallow, Up(P));
        Assert.False(_keys.Holds(P));
        Assert.Equal(Answer.Press, Down(D));            // still held, for the next one
        Assert.Equal(Answer.Swallow, Up(CapsLock));
        Assert.Equal(Answer.Swallow, Down(D));          // still repeating: no "dddd" in the text
        Assert.Equal(Answer.Swallow, Up(D));
        Assert.Equal(Answer.Pass, Down(D));
    }

    [Fact]
    public void Modifiers_and_keys_that_were_down_already_stay_as_they_are()
    {
        Assert.Equal(Answer.Pass, Down(D));
        _down.Add(D);
        Down(CapsLock);
        Assert.Equal(Answer.Pass, Down(D));
        Assert.Equal(Answer.Pass, Up(D));
        Assert.Equal(Answer.Pass, Down(LeftShift));
        Assert.Equal(Answer.Press, Down(P));
        Assert.Equal(Answer.Pass, Up(LeftShift));
    }

    [Fact]
    public void Two_quick_taps_are_the_real_caps_lock()
    {
        Assert.Equal(Answer.Swallow, Tap());
        Assert.Equal(Answer.Lock, Tap());
        Assert.Equal(Answer.Swallow, Tap());   // a third one starts over
        Assert.Equal(Answer.Lock, Tap());
    }

    [Fact]
    public void Other_taps_do_nothing()
    {
        Assert.Equal(Answer.Swallow, Tap());
        Assert.Equal(Answer.Swallow, Tap(pause: 400));               // too late
        Assert.Equal(Answer.Swallow, Tap(length: 260));              // too long
        Assert.Equal(Answer.Swallow, Tap());
        Down(P);
        Up(P);
        Assert.Equal(Answer.Swallow, Tap());                         // a key in between
        Down(CapsLock);
        Down(P);
        Up(P);
        Assert.Equal(Answer.Swallow, Up(CapsLock));                  // used
        Assert.Equal(Answer.Swallow, Tap());
    }

    [Fact]
    public void After_a_reset_typing_is_typing()
    {
        Down(CapsLock);
        Down(P);
        _keys.Reset();
        Assert.False(_keys.Holds(P));
        Assert.Equal(Answer.Pass, Down(D));
        Assert.Equal(Answer.Pass, Up(CapsLock));   // the one from before
    }
}
