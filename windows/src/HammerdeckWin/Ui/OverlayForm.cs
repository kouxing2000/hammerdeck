using HammerdeckWin.Platform;

namespace HammerdeckWin.Ui;

/// <summary>
/// The base of the panels features put over other windows: no frame, always on top, shown
/// without taking the keyboard from the app in use. Sizes are in logical (96-dpi) pixels
/// times the scale of the display the panel is made for.
/// </summary>
internal abstract class OverlayForm : Form
{
    protected static readonly Color Card = Color.FromArgb(36, 36, 38);
    protected static readonly Color Edge = Color.FromArgb(70, 70, 74);
    protected static readonly Color Strong = Color.White;
    protected static readonly Color Soft = Color.FromArgb(0xB8, 0xB8, 0xBC);

    private readonly bool _clickThrough;

    protected OverlayForm(UiScreen screen, bool clickThrough)
    {
        _clickThrough = clickThrough;
        Target = screen;
        AutoScaleMode = AutoScaleMode.None;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        BackColor = Card;
        DoubleBuffered = true;
    }

    protected UiScreen Target { get; }
    protected int S(float logical) => (int)Math.Round(logical * Target.Scale);

    /// <summary>In real pixels, so it is right on a display whose scale differs from the main one's.</summary>
    protected Font ScaledFont(string family, float points, FontStyle style = FontStyle.Regular) =>
        new(family, points * 96f / 72f * Target.Scale, style, GraphicsUnit.Pixel);

    protected override bool ShowWithoutActivation => true;

    protected override CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= Win32.WS_EX_TOPMOST;
            // Click-through also needs a layered window, which Opacity < 1 makes it. A panel that
            // takes clicks stays in Alt+Tab: the way to it without a mouse.
            if (_clickThrough) cp.ExStyle |= Win32.WS_EX_TOOLWINDOW | Win32.WS_EX_NOACTIVATE | Win32.WS_EX_TRANSPARENT;
            return cp;
        }
    }

    public void ShowOnTop()
    {
        Show();
        Win32.SetWindowPos(Handle, Win32.HWND_TOPMOST, 0, 0, 0, 0,
            Win32.SWP_NOMOVE | Win32.SWP_NOSIZE | Win32.SWP_NOACTIVATE);
    }

    protected override void WndProc(ref Message m)
    {
        // Already laid out for the target display; WinForms would scale it once more.
        if (m.Msg == Win32.WM_DPICHANGED) return;
        base.WndProc(ref m);
    }
}

/// <summary>A display and its scale (1 = 96 dpi).</summary>
internal sealed record UiScreen(Rectangle Bounds, Rectangle WorkingArea, float Scale)
{
    /// <summary>The one under the mouse pointer, which is where the user is looking.</summary>
    public static UiScreen InUse()
    {
        var at = Cursor.Position;
        var screen = Screen.FromPoint(at);
        var monitor = Win32.MonitorFromPoint(at, 2 /* MONITOR_DEFAULTTONEAREST */);
        float scale = Win32.GetDpiForMonitor(monitor, 0, out var dpi, out _) == 0 ? dpi / 96f : 1f;
        return new UiScreen(screen.Bounds, screen.WorkingArea, scale);
    }
}
