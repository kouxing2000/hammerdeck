using System.Drawing.Text;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Ui;

/// <summary>The real <see cref="IPanelHost"/>.</summary>
internal sealed class FormsPanelHost : IPanelHost
{
    private const int MaxCards = 5;       // a burst must not climb off the screen
    private const int Gap = 10;

    private readonly List<ToastForm> _cards = new();   // oldest first

    public void Notify(string title, string text)
    {
        // One display for the whole stack, so a new card never leaves the others behind.
        var card = new ToastForm(_cards.FirstOrDefault()?.Screen_ ?? UiScreen.InUse(), title, text);
        _cards.Add(card);
        if (_cards.Count > MaxCards) Remove(_cards[0]);
        Restack();
        card.ShowOnTop();
        CloseLater(5, () => { Remove(card); Restack(); });
    }

    public void Alert(string text)
    {
        var card = new ToastForm(UiScreen.InUse(), null, text);
        card.PlaceInMiddle();
        card.ShowOnTop();
        CloseLater(2, card.Dispose);
    }

    public IBanner ShowBanner(string text)
    {
        var banner = new BannerForm(UiScreen.InUse(), text);
        banner.ShowOnTop();
        return banner;
    }

    public IDisposable ShowKeyHint(string title, string text)
    {
        var card = new ToastForm(UiScreen.InUse(), title, text);
        card.PlaceInMiddle();
        card.ShowOnTop();
        return card;
    }

    public IDisposable AskChoice(string title, IReadOnlyList<string> infos, IReadOnlyList<ChoiceItem> items, Action<int?> onDone)
    {
        var dialog = new ChoiceForm(UiScreen.InUse(), title, infos, items, onDone);
        dialog.ShowOnTop();
        return dialog;
    }

    private void Remove(ToastForm card)
    {
        if (_cards.Remove(card)) card.Dispose();
    }

    // Bottom right, above the taskbar, the newest lowest: where Windows shows its own.
    private void Restack()
    {
        int bottom = 0;
        foreach (var card in Enumerable.Reverse(_cards)) bottom += card.PlaceInCorner(bottom, Gap);
    }

    private static void CloseLater(double seconds, Action close)
    {
        var timer = new System.Windows.Forms.Timer { Interval = (int)(seconds * 1000) };
        timer.Tick += (_, _) => { timer.Dispose(); close(); };
        timer.Start();
    }
}

/// <summary>A card with a title and a text (notify), or one centered line (alert).</summary>
internal sealed class ToastForm : OverlayForm
{
    private const int Width_ = 340, Pad = 14;

    private readonly string? _title;
    private readonly string _text;

    public ToastForm(UiScreen screen, string? title, string text) : base(screen, clickThrough: true)
    {
        _title = string.IsNullOrEmpty(title) ? null : title;
        _text = text;
        Opacity = 0.96;
        Text = _title ?? text;
        using var bmp = new Bitmap(1, 1);
        using var g = Graphics.FromImage(bmp);
        Size = new Size(S(Width_), (int)Math.Ceiling(Render(g, draw: false)));
    }

    public UiScreen Screen_ => Target;

    /// <summary>Put it <paramref name="above"/> px over the corner; returns the room it takes.</summary>
    public int PlaceInCorner(int above, int gap)
    {
        var area = Target.WorkingArea;
        Location = new Point(area.Right - Width - S(gap), area.Bottom - above - Height - S(gap));
        return Height + S(gap);
    }

    public void PlaceInMiddle()
    {
        var area = Target.WorkingArea;
        Location = new Point(area.Left + (area.Width - Width) / 2, area.Top + (area.Height - Height) / 6);   // clear of a dialog, which is centered
    }

    protected override void OnPaint(PaintEventArgs e) => Render(e.Graphics, draw: true);

    // One pass both measures and draws, so the two cannot disagree. Returns the height.
    private float Render(Graphics g, bool draw)
    {
        g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;
        using var head = ScaledFont("Segoe UI Semibold", 10.5f);
        using var body = ScaledFont("Segoe UI", _title == null ? 11f : 9.5f);
        using var center = new StringFormat { Alignment = _title == null ? StringAlignment.Center : StringAlignment.Near };
        using var strong = new SolidBrush(Strong);
        using var soft = new SolidBrush(_title == null ? Strong : Soft);

        float x = S(Pad), y = S(Pad), width = S(Width_) - 2 * S(Pad);
        if (_title != null) Line(_title, head, strong, S(3));
        Line(_text, body, soft, 0);
        if (draw)
        {
            using var edge = new Pen(Edge);
            g.DrawRectangle(edge, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
        }
        return y + S(Pad);

        void Line(string s, Font font, Brush brush, float after)
        {
            float h = g.MeasureString(s, font, new SizeF(width, 10000), center).Height;
            if (draw) g.DrawString(s, font, brush, new RectangleF(x, y, width, h + 1), center);
            y += h + after;
        }
    }
}

/// <summary>A red strip along the top of the screen; clicks go through it.</summary>
internal sealed class BannerForm : OverlayForm, IBanner
{
    public BannerForm(UiScreen screen, string text) : base(screen, clickThrough: true)
    {
        BackColor = Color.FromArgb(204, 26, 26);
        Opacity = 0.88;
        Text = text;
        Bounds = new Rectangle(screen.Bounds.Left, screen.Bounds.Top, screen.Bounds.Width, S(44));
    }

    public void SetText(string text)
    {
        if (IsDisposed || Text == text) return;
        Text = text;
        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        using var font = ScaledFont("Segoe UI Semibold", 14f);
        using var middle = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
        e.Graphics.DrawString(Text, font, Brushes.White, ClientRectangle, middle);
    }
}

/// <summary>
/// The choice dialog. It opens on top but does not take the keyboard: someone typing when
/// it appears must not pick an answer with their next Enter. After a click on it or Alt+Tab,
/// the arrow keys, Enter and Esc work too. Real buttons, so screen readers can read it.
/// </summary>
internal sealed class ChoiceForm : OverlayForm
{
    private const int Width_ = 400, Pad = 18, Row = 38;

    // The icon tokens name SF Symbols; these are the nearest in the font Windows ships.
    private static readonly Dictionary<string, string> Glyphs = new()
    {
        ["symbol:clock"] = "\uE823",
        ["symbol:clock.arrow.circlepath"] = "\uE81C",
        ["symbol:moon.stars"] = "\uE708",
        ["symbol:lock"] = "\uE72E",
        ["symbol:powersleep"] = "\uE7E8",
        ["symbol:checkmark.circle"] = "\uE73E",
        ["symbol:zzz"] = "\uE823",
    };

    // The dialog comes up in the middle of the display, often right under the pointer, while
    // a click may be on its way to whatever was there: it must not put the PC to sleep.
    internal const int SettleMs = 800;

    private readonly Action<int?> _onDone;
    private long _shownAt;

    public ChoiceForm(UiScreen screen, string title, IReadOnlyList<string> infos, IReadOnlyList<ChoiceItem> items,
        Action<int?> onDone) : base(screen, clickThrough: false)
    {
        _onDone = onDone;
        Text = title;
        Font = ScaledFont("Segoe UI", 10f);
        int inner = S(Width_) - 2 * S(Pad), y = S(Pad);

        int closeSize = S(26);
        var close = Flat(new Button
        {
            Text = "\uE711", AccessibleName = "Close", Font = ScaledFont("Segoe MDL2 Assets", 8f), ForeColor = Soft,
            Bounds = new Rectangle(S(Width_) - closeSize - S(8), S(8), closeSize, closeSize), TabStop = false,
        }, Card);
        close.Click += (_, _) => Press(null);
        Controls.Add(close);

        y += AddText(title, ScaledFont("Segoe UI Semibold", 13f), Strong, inner - closeSize, y) + S(6);
        foreach (var info in infos) y += AddText(info, Font, Soft, inner, y) + S(2);
        y += S(12);

        // Set on each button, not inherited: on a display whose scale differs from the main one's
        // WinForms scales the form's own font once more, and with it any that is inherited.
        var text = ScaledFont("Segoe UI", 10f);
        for (int i = 0; i < items.Count; i++)
        {
            int index = i;
            var button = Flat(new Button
            {
                Text = "  " + items[i].Text, AccessibleName = items[i].Text, Font = text, ForeColor = Strong,
                TextAlign = ContentAlignment.MiddleLeft, ImageAlign = ContentAlignment.MiddleLeft,
                TextImageRelation = TextImageRelation.ImageBeforeText, Padding = new Padding(S(8), 0, S(8), 0),
                UseMnemonic = false, Bounds = new Rectangle(S(Pad), y, inner, S(Row)),
            }, Color.FromArgb(52, 52, 56));
            if (items[i].Icon is string icon && Glyphs.TryGetValue(icon, out var glyph)) button.Image = GlyphImage(glyph);
            button.Click += (_, _) => Press(index);
            Controls.Add(button);
            y += S(Row) + S(6);
        }

        Size = new Size(S(Width_), y - S(6) + S(Pad));
        var area = screen.WorkingArea;
        Location = new Point(area.Left + (area.Width - Width) / 2, area.Top + (area.Height - Height) / 2);
    }

    protected override void OnVisibleChanged(EventArgs e)
    {
        if (Visible) _shownAt = Environment.TickCount64;
        base.OnVisibleChanged(e);
    }

    private void Press(int? index)
    {
        if (Environment.TickCount64 - _shownAt >= SettleMs) Done(index);
    }

    // After the click has been dealt with: the answer closes this form.
    private void Done(int? index) => BeginInvoke(() => _onDone(index));

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
    {
        if (keyData != Keys.Escape) return base.ProcessCmdKey(ref msg, keyData);
        Done(null);
        return true;
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (e.CloseReason == CloseReason.UserClosing)   // Alt+F4
        {
            e.Cancel = true;
            Done(null);
        }
        base.OnFormClosing(e);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        using var edge = new Pen(Edge);
        e.Graphics.DrawRectangle(edge, 0, 0, ClientSize.Width - 1, ClientSize.Height - 1);
    }

    private int AddText(string text, Font font, Color color, int width, int y)
    {
        var label = new Label
        {
            Text = text, Font = font, ForeColor = color, UseMnemonic = false, AutoSize = true,
            MaximumSize = new Size(width, 0), Location = new Point(S(Pad) - S(2), y),
        };
        Controls.Add(label);
        return label.PreferredHeight;
    }

    private static Button Flat(Button b, Color back)
    {
        b.FlatStyle = FlatStyle.Flat;
        b.BackColor = back;
        b.FlatAppearance.BorderSize = 0;
        b.FlatAppearance.MouseOverBackColor = Color.FromArgb(70, 70, 76);
        b.FlatAppearance.MouseDownBackColor = Color.FromArgb(84, 84, 92);
        return b;
    }

    private Bitmap GlyphImage(string glyph)
    {
        int size = S(20);
        var bmp = new Bitmap(size, size);
        using var g = Graphics.FromImage(bmp);
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        using var font = ScaledFont("Segoe MDL2 Assets", 11f);
        using var brush = new SolidBrush(Color.FromArgb(0x4F, 0xC3, 0xF7));
        using var middle = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
        g.DrawString(glyph, font, brush, new RectangleF(0, 0, size, size), middle);
        return bmp;
    }
}
