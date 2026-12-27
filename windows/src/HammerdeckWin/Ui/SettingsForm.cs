using System.ComponentModel;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Ui;

/// <summary>A switch for Hammerdeck as a whole. <paramref name="Get"/> is asked again after
/// <paramref name="Set"/>, which may fail.</summary>
internal sealed record HostSwitch(string Label, string Hint, Func<bool> Get, Action<bool> Set);

/// <summary>
/// The Settings window: the features on the left, the chosen one on the right. It shows what
/// <see cref="HostRuntime.Features"/> says and hands every change back, so names, ranges and
/// what may be entered are the shared Lua's business. A change applies at once: a switch or a
/// choice when it is made, what is typed on Enter or when the field is left.
/// </summary>
internal sealed class SettingsForm : Form
{
    private const int ListWidth = 210, Pad = 20;

    private readonly Func<HostRuntime?> _runtime;
    private readonly IReadOnlyList<HostSwitch> _general;
    private readonly StartRecording _record;
    private readonly ListBox _list = new()
    {
        DrawMode = DrawMode.OwnerDrawFixed, BorderStyle = BorderStyle.None, IntegralHeight = false, Dock = DockStyle.Left,
        AccessibleName = "Settings pages",
    };
    private readonly Panel _edge = new() { Dock = DockStyle.Left, BackColor = SystemColors.ControlLight };
    private readonly Panel _page = new() { Dock = DockStyle.Fill, AutoScroll = true };

    private float _scale;
    private Font _bold = null!, _title = null!, _small = null!;
    private string? _pageId, _pageShape;   // what the page was built for
    private List<Action<FeatureRow>> _refresh = new();
    private List<Field> _fields = new();
    private Action? _stopRecording;
    private bool _filling;   // the controls are changing, not the user

    /// <param name="runtime">The live one: Reload makes another.</param>
    public SettingsForm(UiScreen screen, Func<HostRuntime?> runtime, IReadOnlyList<HostSwitch> general, StartRecording record)
    {
        (_runtime, _general, _record, _scale) = (runtime, general, record, screen.Scale);
        AutoScaleMode = AutoScaleMode.None;
        Text = "Hammerdeck Settings";
        BackColor = SystemColors.Window;
        ForeColor = SystemColors.WindowText;
        StartPosition = FormStartPosition.Manual;
        var area = screen.WorkingArea;
        var size = new Size(Math.Min(S(780), area.Width), Math.Min(S(580), area.Height));
        Bounds = new Rectangle(area.Left + (area.Width - size.Width) / 2, area.Top + (area.Height - size.Height) / 2, size.Width, size.Height);
        Controls.AddRange([_page, _edge, _list]);   // the last one docks first
        _list.TabIndex = 0;
        _page.TabIndex = 1;
        _list.DrawItem += DrawEntry;
        _list.SelectedIndexChanged += (_, _) =>
        {
            if (!_filling && _list.SelectedItem is Entry entry && entry.Id != _pageId) ShowPage(entry.Id);
        };
        CreateHandle();   // WinForms scales the font a window has when its handle is made
        FitScale();
        Reload();
    }

    private int S(float logical) => (int)Math.Round(logical * _scale);

    // In real pixels, for the display the window is on.
    private void FitScale()
    {
        var family = SystemFonts.MessageBoxFont!.FontFamily;   // the one the user's language needs
        Font Make(float points, FontStyle style = FontStyle.Regular) => new(family, points * 96f / 72f * _scale, style, GraphicsUnit.Pixel);
        (Font, _bold, _title, _small) = (Make(9.5f), Make(9.5f, FontStyle.Bold), Make(15f), Make(9f));
        MinimumSize = new Size(S(620), S(400));
        _list.Width = S(ListWidth);
        _list.ItemHeight = S(32);
        _edge.Width = Math.Max(1, S(1));
        _page.Padding = new Padding(S(Pad), S(Pad - 4), S(Pad), S(Pad));
    }

    protected override void OnDpiChanged(DpiChangedEventArgs e)
    {
        // On a display of another scale: all of it is laid out anew, WinForms would only stretch
        // it. Later, when the controls have heard of the move as well.
        _scale = e.DeviceDpiNew / 96f;
        MinimumSize = Size.Empty;
        base.OnDpiChanged(e);
        Bounds = e.SuggestedRectangle;   // which WinForms leaves to a form that scales itself
        BeginInvoke(() =>
        {
            Commit();
            var old = new[] { _bold, _title, _small };   // not Font: WinForms has put its own there
            FitScale();
            ShowPage(_pageId);
            foreach (var font in old) font.Dispose();   // now nothing on the page uses them
        });
    }

    // --- the list ---------------------------------------------------------------------------

    private sealed class Entry(string? id, string name)
    {
        public string? Id => id;   // null: General
        public string Name => name;
        public string State = "";
        public bool Trouble;
        // What a screen reader says.
        public override string ToString() => name + (State == "" ? "" : ", " + State) + (Trouble ? ", needs attention" : "");
    }

    private void DrawEntry(object? sender, DrawItemEventArgs e)
    {
        if (e.Index < 0 || _list.Items[e.Index] is not Entry entry) return;
        e.DrawBackground();
        bool chosen = (e.State & DrawItemState.Selected) != 0;
        var area = Rectangle.Inflate(e.Bounds, -S(12), 0);
        const TextFormatFlags Line = TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix;
        var state = (entry.Trouble ? "\u26A0 " : "") + entry.State;
        TextRenderer.DrawText(e.Graphics, state, _small, area,
            chosen ? e.ForeColor : entry.Trouble ? Red : SystemColors.GrayText, Line | TextFormatFlags.Right);
        area.Width -= TextRenderer.MeasureText(e.Graphics, state, _small).Width + S(4);
        TextRenderer.DrawText(e.Graphics, entry.Name, Font, area, e.ForeColor, Line | TextFormatFlags.EndEllipsis);
        e.DrawFocusRectangle();
    }

    private static Color Red => SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(0xB3, 0x26, 0x1E);

    /// <summary>Show how things are now: they also change from the tray menu, and with Reload.
    /// What the user is typing stays.</summary>
    public void Reload()
    {
        var features = _runtime()?.Features() ?? [];
        _filling = true;
        if (!_list.Items.OfType<Entry>().Select(e => (e.Id, e.Name)).SequenceEqual([(null, "General"), .. features.Select(f => ((string?)f.Id, f.Name))]))
        {
            _list.Items.Clear();
            _list.Items.Add(new Entry(null, "General"));
            foreach (var f in features) _list.Items.Add(new Entry(f.Id, f.Name));
            if (features.All(f => f.Id != _pageId)) _pageId = null;
            _list.SelectedItem = _list.Items.OfType<Entry>().First(e => e.Id == _pageId);
        }
        foreach (var f in features)
        {
            var entry = _list.Items.OfType<Entry>().First(e => e.Id == f.Id);
            entry.State = f.Enabled ? "On" : "Off";
            entry.Trouble = f.Problems.Count > 0 || f.Options.Any(o => o.Problem != null);
        }
        _filling = false;
        _list.Invalidate();
        var feature = features.FirstOrDefault(f => f.Id == _pageId);
        if (_pageShape != Shape(feature, features.Count > 0)) ShowPage(_pageId);
        else Fill(feature);
    }

    // --- the page ---------------------------------------------------------------------------

    private static string Shape(FeatureRow? f, bool running) => f == null ? $"general {running}"
        : string.Join("|", f.Options.Select(o => o.Key).Concat(f.Actions.Select(a => $"{a.Id}:{a.Automatic}")).Prepend(f.Name));

    private void ShowPage(string? id)
    {
        Commit();
        _stopRecording?.Invoke();
        (_refresh, _fields) = (new(), new());
        var features = _runtime()?.Features() ?? [];
        var feature = features.FirstOrDefault(f => f.Id == id);
        (_pageId, _pageShape) = (id, Shape(feature, features.Count > 0));

        var parts = (feature != null ? FeaturePage(feature) : GeneralPage(features.Count > 0)).ToArray();

        SuspendLayout();
        var old = _page.Controls.Cast<Control>().ToList();
        for (int i = 0; i < parts.Length; i++) parts[i].TabIndex = i;
        _page.Controls.AddRange(parts.Reverse().ToArray());   // the last one docks first
        foreach (var c in old) c.Dispose();
        _page.AutoScrollPosition = Point.Empty;
        ResumeLayout();
        Fill(feature);
    }

    private void Fill(FeatureRow? feature)
    {
        _filling = true;
        if (feature != null) foreach (var refresh in _refresh.ToList()) refresh(feature);
        _filling = false;
    }

    private IEnumerable<Control> GeneralPage(bool running)
    {
        var rows = Rows();
        AddWide(rows, TextLabel("General", _title), 6);
        if (!running)
            AddWide(rows, TextLabel("Hammerdeck could not start its features. See Open logs in the tray menu.", color: Red), 6);
        foreach (var s in _general)
        {
            var box = Switch(s.Label);
            box.Checked = s.Get();
            box.CheckedChanged += (_, _) =>
            {
                if (_filling || box.Checked == s.Get()) return;
                s.Set(box.Checked);
                box.Checked = s.Get();
            };
            AddWide(rows, box, 8);
            if (s.Hint != "") AddWide(rows, TextLabel(s.Hint, _small, SystemColors.GrayText), 0, indent: 18);
            _generalSwitches.Add((box, s));
        }
        return [rows];
    }

    private readonly List<(CheckBox Box, HostSwitch Switch)> _generalSwitches = new();

    /// <summary>One of the switches for Hammerdeck as a whole was changed elsewhere.</summary>
    public void ReloadGeneral()
    {
        _generalSwitches.RemoveAll(g => g.Box.IsDisposed);
        foreach (var (box, s) in _generalSwitches) box.Checked = s.Get();
    }

    private IEnumerable<Control> FeaturePage(FeatureRow feature)
    {
        var id = feature.Id;
        var rows = Rows();
        yield return rows;
        var on = Switch("On");
        on.AccessibleName = feature.Name;
        on.Anchor = AnchorStyles.Right;
        on.CheckedChanged += (_, _) =>
        {
            if (_filling) return;
            _runtime()?.SetEnabled(id, on.Checked);
            Reload();
        };
        AddRow(rows, 0, (TextLabel(feature.Name, _title), 1), (on, 2));
        AddWide(rows, TextLabel(feature.Description, color: SystemColors.GrayText), 4);
        var failed = new Note(Red);
        AddWide(rows, failed, 8);
        _refresh.Add(f =>
        {
            on.Checked = f.Enabled;
            failed.Say(f.Enabled && f.Reason != null ? "It could not start: " + f.Reason : "");
        });

        if (feature.Options.Count > 0) yield return rows = Rows("Options");
        foreach (var o in feature.Options) AddOption(rows, id, o);

        // By what makes them run: keys, or a clock.
        if (feature.Actions.Any(a => a.Automatic == null)) yield return rows = Rows("Shortcuts");
        foreach (var a in feature.Actions.Where(a => a.Automatic == null)) AddShortcut(rows, feature, a);
        if (feature.Actions.Any(a => a.Automatic != null)) yield return rows = Rows("Runs by itself");
        foreach (var a in feature.Actions.Where(a => a.Automatic != null))
            AddRow(rows, 6, (TextLabel(a.Label), 1), (new Label { Text = a.Automatic, AutoSize = true, UseMnemonic = false, Anchor = AnchorStyles.Right }, 2));
    }

    // --- options ----------------------------------------------------------------------------

    /// <summary>What the user types into. It is handed over by <see cref="Commit"/>.</summary>
    private sealed class Field(Control box, Func<bool> commit)
    {
        public Control Box => box;
        public bool Edited;    // not handed over yet
        public bool Refused;   // what is in it was, and is still there to be corrected
        public bool Commit() => !Edited || commit();
    }

    // Everything typed and not handed over yet. False when some of it was refused.
    private bool Commit() => _fields.ToList().Aggregate(true, (all, f) => f.Commit() && all);

    private void AddOption(TableLayoutPanel rows, string id, OptionRow option)
    {
        var note = new Note(Red, _small);
        var reset = Button("Reset", "Reset " + option.Label);
        reset.Anchor = AnchorStyles.Right;
        Control editor;
        Field? field = null;
        Action<OptionRow> show;
        string Shown(OptionRow o) => o.Problem == null ? $"{o.Value}" : "";
        var now = option;

        bool Set(object? value)
        {
            var why = _runtime()?.SetOption(id, option.Key, value);
            if (field != null) (field.Edited, field.Refused) = (false, why != null);
            if (why == null) Reload();
            else
            {
                note.Say(why + (Shown(now) == "" ? "" : $" Still using {Shown(now)}."));
                reset.Visible = true;
            }
            return why == null;
        }

        switch (option.Type)
        {
            case "bool":
                var check = Switch(option.Label);
                check.CheckedChanged += (_, _) => { if (!_filling) Set(check.Checked); };
                show = o => check.Checked = o.Value is true;
                editor = check;
                break;
            case "enum":
                var list = new ChoiceBox { DropDownStyle = ComboBoxStyle.DropDownList };
                foreach (var c in option.Choices) list.Items.Add(c.Label);
                list.Width = Math.Min(S(280), option.Choices.Max(c => TextRenderer.MeasureText(c.Label, Font).Width) + S(30));
                list.SelectedIndexChanged += (_, _) => { if (!_filling && list.SelectedIndex >= 0) Set(option.Choices[list.SelectedIndex].Value); };
                show = o => list.SelectedIndex = option.Choices.ToList().FindIndex(c => Equals(c.Value, o.Value));
                editor = list;
                break;
            default:
                bool number = option.Type == "int";
                editor = number ? new NumberBox(option.Min, option.Max) : new TextBox();
                editor.Width = S(option.Type == "string" ? 250 : 84);
                field = new Field(editor, () => Set(
                    number && long.TryParse(editor.Text.Trim(), out var n) ? n
                    : option.Type == "string" ? editor.Text : editor.Text.Trim()));
                var typed = field;
                _fields.Add(typed);
                editor.TextChanged += (_, _) => { if (!_filling) typed.Edited = true; };
                editor.Leave += (_, _) => typed.Commit();
                editor.KeyDown += (_, e) =>
                {
                    if (e.KeyCode is not (Keys.Enter or Keys.Escape)) return;
                    e.SuppressKeyPress = true;
                    if (e.KeyCode == Keys.Enter) typed.Commit();
                    else
                    {
                        typed.Edited = typed.Refused = false;
                        Reload();
                    }
                };
                show = o => { if (typed is { Edited: false, Refused: false }) editor.Text = $"{o.Value}"; };
                break;
        }
        editor.AccessibleName = option.Label;
        editor.Anchor = AnchorStyles.Left;   // half way up the row
        reset.Click += (_, _) =>
        {
            editor.Focus();   // the button is about to go
            Set(null);
        };

        // As high as Reset, so that nothing moves when it comes or goes.
        var label = option.Type == "bool" ? editor : TextLabel(option.Label);
        label.MinimumSize = new Size(0, S(30));
        if (label is Label text) text.TextAlign = ContentAlignment.MiddleLeft;
        if (label == editor) AddRow(rows, 2, (editor, 2), (reset, 1));
        else AddRow(rows, 2, (label, 1), (editor, 1), (reset, 1));
        AddWide(rows, note, 0);
        if (option.Button != null)
        {
            var button = Button(option.Button, option.Button + ": " + option.Label);
            button.Click += (_, _) =>
            {
                if (Commit() && field is not { Refused: true } && _runtime()?.RunOptionAction(id, option.Key) is string why)
                    note.Say(why);
            };
            AddRow(rows, 2, (new Label { AutoSize = true }, 1), (button, 2));
            button.Anchor = AnchorStyles.Left;
            _refresh.Add(f => button.Enabled = f.Enabled);   // it is the running feature that answers
        }
        if (option.Hint != "") AddWide(rows, TextLabel(option.Hint, _small, SystemColors.GrayText), 0);

        _refresh.Add(f =>
        {
            now = f.Options.First(o => o.Key == option.Key);
            show(now);
            reset.Visible = now.Changed || now.Problem != null || field is { Refused: true };
            if (field is not { Refused: true }) note.Say(now.Problem ?? "");
        });
    }

    // --- shortcuts --------------------------------------------------------------------------

    private void AddShortcut(TableLayoutPanel rows, FeatureRow feature, ActionRow action)
    {
        var id = feature.Id;
        var keys = new Label
        {
            AutoSize = true, MinimumSize = new Size(S(150), 0), Padding = new Padding(S(6), S(5), S(6), S(5)),
            BorderStyle = BorderStyle.FixedSingle, TextAlign = ContentAlignment.MiddleCenter, UseMnemonic = false,
        };
        Button change = Button("Change...", "Change " + action.Label), reset = Button("Reset", "Reset " + action.Label),
            use = Button("", "");
        var note = new Note(Red, _small);
        var now = action;
        string? refused = null;        // why the last attempt failed
        Shortcut? wanted = null;       // what the question is about; null: the default
        bool recording = false, asking = false;

        void Show()
        {
            (change.Text, change.AccessibleName) = recording || asking ? ("Cancel", "Cancel: " + action.Label) : ("Change...", "Change " + action.Label);
            keys.Text = recording ? "Press the new keys..." : asking ? wanted?.Text ?? "Default" : now.Keys ?? "None";
            keys.ForeColor = recording ? SystemColors.HotTrack : ForeColor;
            keys.AccessibleName = $"{action.Label}: {keys.Text}";
            reset.Visible = now.Changed && !recording && !asking;
            use.Visible = asking || !recording && now.Claim != null;
            use.Text = asking || now.HeldByUs ? "Use it here" : "Try again";
            use.AccessibleName = $"{use.Text}: {action.Label}";
            if (!asking) note.Say(refused ?? (recording ? "" : now.Problem ?? ""));
            if (recording && refused == null) note.Say($"Esc cancels.{(now.Keys == null ? "" : $" Now: {now.Keys}")}", quiet: true);
        }

        void Stop()
        {
            if (!recording && !asking) return;
            if (recording) _stopRecording?.Invoke();
            asking = false;
            refused = null;
            Show();
        }

        void Give(bool take)
        {
            if (!take && _runtime()?.Holder(id, action.Id, wanted) is string holder)
            {
                (asking, refused) = (true, null);
                note.Say(holder);
                Show();
                use.Focus();
                return;
            }
            asking = false;
            change.Focus();
            refused = _runtime()?.SetShortcut(id, action.Id, wanted, take);
            Show();
            if (refused == null) Reload();
        }

        void Record()
        {
            refused = null;
            IDisposable? recorder = null;
            try
            {
                recorder = _record((held, key) =>
                {
                    if (held == Modifiers.None && key == 0) keys.Text = "Press the new keys...";
                    else keys.Text = KeyNames.Text(held, key == 0 ? null : KeyNames.KeyName(key) ?? "?") + (key == 0 ? "+..." : "");
                }, (held, key) =>
                {
                    if ((held, key) == (Modifiers.None, (int)Keys.Escape)) { Stop(); return; }
                    refused = KeyNames.WhyNoShortcut(held, key);
                    if (refused != null) { Show(); return; }   // and wait for the next try
                    _stopRecording?.Invoke();
                    wanted = new Shortcut(held, key);
                    Give(take: false);
                });
            }
            catch (Win32Exception e)
            {
                refused = "Windows does not let Hammerdeck see the keys: " + e.Message;
                Show();
                return;
            }
            recording = true;
            _stopRecording = () =>
            {
                recorder.Dispose();
                _stopRecording = null;
                recording = false;
                if (!keys.IsDisposed) Show();
            };
            Show();
        }

        change.Click += (_, _) =>
        {
            if (recording || asking) { Stop(); return; }
            _stopRecording?.Invoke();   // of another row
            Record();
        };
        reset.Click += (_, _) => { wanted = null; Give(take: false); };
        use.Click += (_, _) =>
        {
            if (asking) { Give(take: true); return; }
            refused = now.Claim is string claim ? _runtime()?.TakeShortcut(claim) : null;
            change.Focus();
            Reload();
        };

        var buttons = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = Padding.Empty, Anchor = AnchorStyles.Right };
        keys.Margin = new Padding(0, S(2), S(6), S(2));
        foreach (var b in new[] { use, change, reset }) b.Anchor = AnchorStyles.None;   // half way up the keys
        buttons.Controls.AddRange([keys, use, change, reset]);
        AddRow(rows, 6, (TextLabel(action.Label), 1), (buttons, 2));
        AddWide(rows, note, 0);
        _refresh.Add(f =>
        {
            var before = now;
            now = f.Actions.First(a => a.Id == action.Id);
            asking = false;   // the tray may have handed the keys to a different feature
            if (now != before) refused = null;
            Show();
        });
    }

    // --- pieces -----------------------------------------------------------------------------

    /// <summary>A line under a row, which takes no room while it is empty and is read out when it
    /// changes.</summary>
    private sealed class Note : Label
    {
        private readonly Color _color;
        private readonly System.Windows.Forms.Timer _click = new() { Interval = 30 };
        private (string Text, bool Quiet) _say = ("", false);

        public Note(Color color, Font? font = null)
        {
            _color = color;
            (AutoSize, UseMnemonic, ForeColor) = (true, false, color);
            if (font != null) SetFont(this, font);
            Anchor = AnchorStyles.Left | AnchorStyles.Right;
            LiveSetting = System.Windows.Forms.Automation.AutomationLiveSetting.Polite;
            Visible = false;
            _click.Tick += (_, _) => Show();
        }

        public void Say(string text, bool quiet = false)
        {
            _say = (text, quiet);
            Show();
        }

        private new void Show()
        {
            // It moves what is below, which must not slip away from under a click that has begun:
            // that click is often what ended the typing this is about.
            _click.Enabled = MouseButtons != MouseButtons.None;
            if (_click.Enabled) return;
            var (text, quiet) = _say;
            ForeColor = quiet ? SystemColors.GrayText : _color;
            if (text == Text && Visible == (text != "")) return;
            Text = text;
            Visible = text != "";
            if (IsHandleCreated && Visible) AccessibilityObject.RaiseLiveRegionChanged();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) _click.Dispose();
            base.Dispose(disposing);
        }
    }

    /// <summary>A number with arrows that stop at the ends of its range. What is typed is not
    /// touched: a <see cref="NumericUpDown"/> would quietly turn 200 into 90.</summary>
    internal sealed class NumberBox(long? min, long? max) : UpDownBase
    {
        public override void UpButton() => Step(1);
        public override void DownButton() => Step(-1);
        protected override void UpdateEditText() { }
        protected override void OnMouseWheel(MouseEventArgs e) => Unscrolled(e);

        private void Step(int by)
        {
            if (long.TryParse(Text, out var n)) Text = $"{Math.Clamp(n + by, min ?? long.MinValue, max ?? long.MaxValue)}";
        }
    }

    private sealed class ChoiceBox : ComboBox
    {
        protected override void OnMouseWheel(MouseEventArgs e)
        {
            if (DroppedDown) base.OnMouseWheel(e);
            else Unscrolled(e);
        }
    }

    // Scrolling the page must not change what the pointer happens to be over.
    private static void Unscrolled(MouseEventArgs e)
    {
        if (e is HandledMouseEventArgs h) h.Handled = true;
    }

    private Label TextLabel(string text, Font? font = null, Color? color = null)
    {
        var label = new Label
        {
            Text = text, ForeColor = color ?? ForeColor, AutoSize = true, UseMnemonic = false,
            Anchor = AnchorStyles.Left | AnchorStyles.Right,
        };
        if (font != null) SetFont(label, font);
        return label;
    }

    // A font that is not the window's. On a display with another scale than the main one
    // WinForms multiplies it when the control gets its handle; ours has the right size already.
    private static void SetFont(Control control, Font font)
    {
        control.Font = font;
        control.HandleCreated += (_, _) => control.Font = font;
    }

    private static CheckBox Switch(string label) => new() { Text = label, AutoSize = true, UseMnemonic = false };

    private Button Button(string text, string spoken) => new()
    {
        Text = text, AccessibleName = spoken, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, UseMnemonic = false,
        Padding = new Padding(S(4), S(1), S(4), S(1)), UseVisualStyleBackColor = true,
    };

    // One part of a page: label, editor, Reset. Only the first one gives way.
    private TableLayoutPanel Rows(string? heading = null)
    {
        var rows = new TableLayoutPanel { Dock = DockStyle.Top, AutoSize = true, ColumnCount = 3 };
        rows.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        rows.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        rows.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, S(heading == "Options" ? 84 : 0)));
        if (heading == null) return rows;
        AddWide(rows, TextLabel(heading, _bold), 18);
        AddWide(rows, new Panel { Height = Math.Max(1, S(1)), BackColor = SystemColors.ControlLight, Anchor = AnchorStyles.Left | AnchorStyles.Right }, 4);
        return rows;
    }

    private void AddWide(TableLayoutPanel rows, Control control, int above, int indent = 0)
    {
        AddRow(rows, above, (control, 3));
        control.Margin = new Padding(S(indent), control.Margin.Top, 0, control.Margin.Bottom);
    }

    private void AddRow(TableLayoutPanel rows, int above, params (Control Control, int Columns)[] cells)
    {
        int row = rows.RowCount++, column = 0;
        rows.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        foreach (var (control, columns) in cells)
        {
            control.Margin = new Padding(0, S(above), column + columns < 3 ? S(8) : 0, S(2));
            rows.Controls.Add(control, column, row);
            if (columns > 1) rows.SetColumnSpan(control, columns);
            column += columns;
        }
    }

    // --- leaving ----------------------------------------------------------------------------

    protected override void OnDeactivate(EventArgs e)
    {
        base.OnDeactivate(e);
        _stopRecording?.Invoke();
        // What is typed stays as it is: somebody may be looking up the rest of it elsewhere.
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        _stopRecording?.Invoke();
        // Say why once, rather than drop what was typed in silence. The second time it closes.
        if (!Commit() && e.CloseReason == CloseReason.UserClosing) e.Cancel = true;
        base.OnFormClosing(e);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) _stopRecording?.Invoke();
        base.Dispose(disposing);
        if (disposing) foreach (var font in new[] { _bold, _title, _small }) font.Dispose();
    }
}
