using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using HammerdeckWin.Platform;
using Microsoft.Win32;

namespace HammerdeckWin.Ui;

internal sealed class FormsWidgetHost : IWidgetHost
{
    public IUsageWidget ShowUsageWidget(int screenIndex)
    {
        var form = new UsageWidgetForm(screenIndex);
        form.ShowNoActivate();
        return form;
    }
}

/// <summary>usage_stats' snapshot() data, as the feature builds it.</summary>
internal sealed record WidgetData(
    long Total, string Updated, long? Avg, IReadOnlyList<WidgetApp> Apps,
    IReadOnlyList<WidgetDay> Week, long WeekTotal)
{
    public static readonly WidgetData Empty = new(0, "", null, [], [], 0);

    public static WidgetData From(object? raw)
    {
        if (raw is not IReadOnlyDictionary<string, object?> d) return Empty;
        var apps = Rows(d.GetValueOrDefault("apps")).Select(a => new WidgetApp(
            Str(a.GetValueOrDefault("app")), Num(a.GetValueOrDefault("secs")),
            Rows(a.GetValueOrDefault("contexts"))
                .Select(c => new WidgetContext(Str(c.GetValueOrDefault("name")), Num(c.GetValueOrDefault("secs"))))
                .ToList())).ToList();
        var week = Rows(d.GetValueOrDefault("week")).Select(w => new WidgetDay(
            Str(w.GetValueOrDefault("label")), Num(w.GetValueOrDefault("secs")),
            w.GetValueOrDefault("today") as bool? ?? false)).ToList();
        long? avg = d.GetValueOrDefault("avg") is { } a ? Num(a) : null;
        return new WidgetData(Num(d.GetValueOrDefault("total")), Str(d.GetValueOrDefault("updated")), avg,
            apps, week, Num(d.GetValueOrDefault("weekTotal")));
    }

    private static IEnumerable<IReadOnlyDictionary<string, object?>> Rows(object? v) =>
        v is List<object?> list ? list.OfType<IReadOnlyDictionary<string, object?>>() : [];

    private static long Num(object? v) => v switch { long l => l, double x => (long)x, _ => 0 };
    private static string Str(object? v) => v as string ?? "";

    public static string FormatTime(long secs)
    {
        if (secs < 60) return "<1m";
        long h = secs / 3600, m = secs % 3600 / 60;
        return h > 0 ? $"{h}h {m}m" : $"{m}m";
    }
}

internal sealed record WidgetApp(string App, long Secs, IReadOnlyList<WidgetContext> Contexts);
internal sealed record WidgetContext(string Name, long Secs);
internal sealed record WidgetDay(string Label, long Secs, bool Today);

/// <summary>
/// The desktop widget: borderless, never activated, kept at the bottom of the
/// z-order, pinned to the bottom-left of the chosen screen's work area. Owner-drawn
/// from <see cref="WidgetData"/>, laid out like the donor's HTML widget.
/// </summary>
internal sealed class UsageWidgetForm : Form, IUsageWidget
{
    private const int LogicalWidth = 300;
    private const int Margin_ = 10;
    private const int Pad = 14;

    private static readonly Color Bg = Color.FromArgb(30, 30, 30);
    private static readonly Color BarBg = Color.FromArgb(20, 255, 255, 255);
    private static readonly Color BarA = Color.FromArgb(0x4F, 0xC3, 0xF7);
    private static readonly Color BarB = Color.FromArgb(0x29, 0xB6, 0xF6);
    private static readonly Color BarToday = Color.FromArgb(0x81, 0xD4, 0xFA);

    private readonly int _screenIndex;
    private WidgetData _data = WidgetData.Empty;

    public UsageWidgetForm(int screenIndex)
    {
        _screenIndex = screenIndex;
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        BackColor = Bg;
        Opacity = 0.9;
        DoubleBuffered = true;
        SystemEvents.DisplaySettingsChanged += OnDisplayChanged;
    }

    protected override bool ShowWithoutActivation => true;

    protected override CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= Win32.WS_EX_TOOLWINDOW | Win32.WS_EX_NOACTIVATE;
            return cp;
        }
    }

    public void ShowNoActivate()
    {
        Relayout();
        Show();
        Win32.SetWindowPos(Handle, Win32.HWND_BOTTOM, 0, 0, 0, 0,
            Win32.SWP_NOMOVE | Win32.SWP_NOSIZE | Win32.SWP_NOACTIVATE);
    }

    public void SetData(object? data)
    {
        _data = WidgetData.From(data);
        Relayout();
        Invalidate();
    }

    // Every z-order change is redirected to the bottom: a desktop widget, not a window.
    protected override void WndProc(ref Message m)
    {
        if (m.Msg == Win32.WM_WINDOWPOSCHANGING)
        {
            var pos = Marshal.PtrToStructure<Win32.WINDOWPOS>(m.LParam);
            pos.hwndInsertAfter = Win32.HWND_BOTTOM;
            pos.flags &= ~Win32.SWP_NOZORDER;
            Marshal.StructureToPtr(pos, m.LParam, false);
        }
        base.WndProc(ref m);
    }

    private void OnDisplayChanged(object? sender, EventArgs e) => BeginInvoke(Relayout);

    private float Scale_ => DeviceDpi / 96f;
    private int S(float logical) => (int)Math.Round(logical * Scale_);

    private void Relayout()
    {
        var screen = _screenIndex == 2
            ? Screen.AllScreens.FirstOrDefault(s => !s.Primary) ?? Screen.PrimaryScreen!
            : Screen.PrimaryScreen!;
        var height = S(Render(null, _data));
        var width = S(LogicalWidth);
        var wa = screen.WorkingArea;
        Bounds = new Rectangle(wa.Left + S(Margin_), wa.Bottom - height - S(Margin_), width, height);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        e.Graphics.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
        e.Graphics.ScaleTransform(Scale_, Scale_);
        Render(e.Graphics, _data);
    }

    // One pass both measures (g == null) and draws, so the two cannot disagree.
    // Returns the content height in logical (96-dpi) pixels.
    internal static float Render(Graphics? g, WidgetData data)
    {
        const float w = LogicalWidth;
        float y = Pad;
        using var title = WidgetFont("Segoe UI Semibold", 9.5f);
        using var big = WidgetFont("Segoe UI", 13f, FontStyle.Bold);
        using var small = WidgetFont("Segoe UI", 7f);
        using var body = WidgetFont("Segoe UI", 8.5f);
        using var bodyBold = WidgetFont("Segoe UI", 8.5f, FontStyle.Bold);

        // header: "Today", avg, total
        DrawText(g, "Today", title, Color.FromArgb(0x99, 0x99, 0x99), Pad, y + 4);
        if (data.Avg is long avg)
            DrawText(g, "avg " + WidgetData.FormatTime(avg), small, Color.FromArgb(0x66, 0x66, 0x66), Pad + 44, y + 7);
        TextRight(g, WidgetData.FormatTime(data.Total), big, Color.White, w - Pad, y);
        y += 26;
        DrawText(g, data.Updated.Length > 0 ? "Updated " + data.Updated : "", small, Color.FromArgb(0x66, 0x66, 0x66), Pad, y);
        y += 18;

        if (data.Apps.Count == 0)
        {
            DrawText(g, "No data yet", body, Color.FromArgb(0x66, 0x66, 0x66), w / 2 - 30, y + 10);
            y += 40;
        }
        long max = Math.Max(1, data.Apps.Count > 0 ? data.Apps.Max(a => a.Secs) : 1);
        foreach (var app in data.Apps)
        {
            DrawText(g, app.App, body, Color.FromArgb(0xDD, 0xDD, 0xDD), Pad, y);
            TextRight(g, WidgetData.FormatTime(app.Secs), bodyBold, Color.FromArgb(0xAA, 0xAA, 0xAA), w - Pad, y);
            y += 17;
            float barW = w - 2 * Pad;
            Bar(g, Pad, y, barW, 4, BarBg, BarBg);
            Bar(g, Pad, y, Math.Max(2, barW * app.Secs / max), 4, BarA, BarB);
            y += 7;
            foreach (var ctx in app.Contexts)
            {
                DrawText(g, ctx.Name, small, Color.FromArgb(0x88, 0x88, 0x88), Pad + 10, y);
                TextRight(g, WidgetData.FormatTime(ctx.Secs), small, Color.FromArgb(0x77, 0x77, 0x77), w - Pad, y);
                y += 14;
            }
            y += 6;
        }

        // this week
        y += 4;
        if (g != null)
        {
            using var pen = new Pen(Color.FromArgb(16, 255, 255, 255));
            g.DrawLine(pen, Pad, y, w - Pad, y);
        }
        y += 10;
        DrawText(g, "This Week", small, Color.FromArgb(0x99, 0x99, 0x99), Pad, y);
        TextRight(g, WidgetData.FormatTime(data.WeekTotal), small, Color.FromArgb(0x88, 0x88, 0x88), w - Pad, y);
        y += 16;

        const float gap = 4, barArea = 40;
        int n = Math.Max(1, data.Week.Count);
        float col = (w - 2 * Pad - gap * (n - 1)) / n;
        long maxDay = Math.Max(1, data.Week.Count > 0 ? data.Week.Max(d => d.Secs) : 1);
        for (int i = 0; i < data.Week.Count; i++)
        {
            var day = data.Week[i];
            float x = Pad + i * (col + gap);
            float h = Math.Max(2, barArea * day.Secs / maxDay);
            if (day.Secs == maxDay && day.Secs >= 60)
                TextCenter(g, WidgetData.FormatTime(day.Secs), small, Color.FromArgb(0x88, 0x88, 0x88), x + col / 2, y);
            Bar(g, x, y + 12 + barArea - h, col, h, day.Today ? BarToday : BarA, day.Today ? BarA : BarB);
            TextCenter(g, day.Label, small, day.Today ? Color.FromArgb(0xAA, 0xAA, 0xAA) : Color.FromArgb(0x66, 0x66, 0x66),
                x + col / 2, y + 14 + barArea);
        }
        y += 12 + barArea + 16;
        return y + Pad - 6;
    }

    // Sized in LOGICAL pixels (points at 96 dpi), never in points: a point-sized font
    // already grows with the device's dpi, and OnPaint's ScaleTransform grows it
    // again, so at 200% the text came out 4x while the layout was 2x.
    internal static Font WidgetFont(string family, float points, FontStyle style = FontStyle.Regular) =>
        new(family, points * 96f / 72f, style, GraphicsUnit.Pixel);

    private static void DrawText(Graphics? g, string s, Font f, Color c, float x, float y)
    {
        if (g == null || s.Length == 0) return;
        using var b = new SolidBrush(c);
        g.DrawString(s, f, b, x, y);
    }

    private static void TextRight(Graphics? g, string s, Font f, Color c, float right, float y)
    {
        if (g == null) return;
        var size = g.MeasureString(s, f);
        DrawText(g, s, f, c, right - size.Width, y);
    }

    private static void TextCenter(Graphics? g, string s, Font f, Color c, float cx, float y)
    {
        if (g == null) return;
        var size = g.MeasureString(s, f);
        DrawText(g, s, f, c, cx - size.Width / 2, y);
    }

    private static void Bar(Graphics? g, float x, float y, float width, float height, Color from, Color to)
    {
        if (g == null || width <= 0 || height <= 0) return;
        using var brush = new LinearGradientBrush(new RectangleF(x, y, width, height + 0.01f), from, to,
            LinearGradientMode.Vertical);
        g.FillRectangle(brush, x, y, width, height);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) SystemEvents.DisplaySettingsChanged -= OnDisplayChanged;
        base.Dispose(disposing);
    }
}

/// <summary>
/// Offscreen rendering at a given dpi, set up the way OnPaint is (device dpi plus a
/// dpi/96 transform): tests, and a way to look at the layout without a desktop.
/// </summary>
internal static class WidgetSnapshot
{
    public static Bitmap Render(object? snapshot, float dpi = 96)
    {
        var data = WidgetData.From(snapshot);
        float scale = dpi / 96f;
        float height = UsageWidgetForm.Render(null, data);
        var bmp = new Bitmap((int)Math.Ceiling(300 * scale), (int)Math.Ceiling(height * scale));
        bmp.SetResolution(dpi, dpi);
        using var g = Graphics.FromImage(bmp);
        g.Clear(Color.FromArgb(30, 30, 30));
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
        g.ScaleTransform(scale, scale);
        UsageWidgetForm.Render(g, data);
        return bmp;
    }
}
