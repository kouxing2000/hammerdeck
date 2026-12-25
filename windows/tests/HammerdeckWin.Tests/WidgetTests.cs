using HammerdeckWin.Ui;

namespace HammerdeckWin.Tests;

public class WidgetTests
{
    // The snapshot shape usage_stats' snapshot() builds, as it arrives over the bridge.
    private static Dictionary<string, object?> Sample() => new()
    {
        ["total"] = 15120L,
        ["updated"] = "14:05",
        ["avg"] = 13800L,
        ["weekTotal"] = 82000L,
        ["apps"] = new List<object?>
        {
            new Dictionary<string, object?>
            {
                ["app"] = "Code", ["secs"] = 7200L,
                ["contexts"] = new List<object?>
                {
                    new Dictionary<string, object?> { ["name"] = "hammerdeck", ["secs"] = 5400L },
                    new Dictionary<string, object?> { ["name"] = "website", ["secs"] = 1800L },
                },
            },
            new Dictionary<string, object?> { ["app"] = "Google Chrome", ["secs"] = 4800L, ["contexts"] = new Dictionary<string, object?>() },
            new Dictionary<string, object?> { ["app"] = "Windows Terminal", ["secs"] = 3120L, ["contexts"] = new Dictionary<string, object?>() },
        },
        ["week"] = new List<object?>
        {
            Day("S", 9000), Day("M", 14000), Day("T", 12500), Day("W", 16000),
            Day("T", 11000), Day("F", 4380), Day("S", 15120, today: true),
        },
    };

    private static Dictionary<string, object?> Day(string label, long secs, bool today = false) =>
        new() { ["label"] = label, ["secs"] = secs, ["today"] = today };

    [Fact]
    public void Snapshot_data_parses_into_the_widget_model()
    {
        var d = WidgetData.From(Sample());
        Assert.Equal(15120, d.Total);
        Assert.Equal(13800, d.Avg);
        Assert.Equal(3, d.Apps.Count);
        Assert.Equal(2, d.Apps[0].Contexts.Count);
        Assert.Empty(d.Apps[1].Contexts);   // an empty Lua table reads as an empty map
        Assert.True(d.Week[6].Today);
        Assert.Equal("4h 12m", WidgetData.FormatTime(15120));
        Assert.Equal("<1m", WidgetData.FormatTime(59));
    }

    [Theory]
    [InlineData(96)]
    [InlineData(192)]
    public void Widget_paints_without_throwing(float dpi)
    {
        using var bitmap = WidgetSnapshot.Render(Sample(), dpi);
        Assert.Equal((int)Math.Ceiling(300 * dpi / 96), bitmap.Width);
        Assert.True(bitmap.Height > 100);
        // HD_WIDGET_PNG=<path> keeps the renderings (<path>-96.png, <path>-192.png), to eyeball the layout.
        var keep = Environment.GetEnvironmentVariable("HD_WIDGET_PNG");
        if (!string.IsNullOrEmpty(keep)) bitmap.Save($"{keep}-{dpi}.png", System.Drawing.Imaging.ImageFormat.Png);
    }

    // At 200% the transform alone must do the scaling: text measured in logical
    // units stays the same width. A point-sized font measured twice as wide here,
    // which drew the live widget's text over its bars.
    [Fact]
    public void Text_size_does_not_depend_on_device_dpi()
    {
        using var font = UsageWidgetForm.WidgetFont("Segoe UI", 8.5f);
        float Measure(float dpi)
        {
            using var bmp = new System.Drawing.Bitmap(10, 10);
            bmp.SetResolution(dpi, dpi);
            using var g = System.Drawing.Graphics.FromImage(bmp);
            g.ScaleTransform(dpi / 96f, dpi / 96f);
            return g.MeasureString("Hearthstone", font).Width;
        }
        Assert.InRange(Measure(192) / Measure(96), 0.9, 1.1);
    }
}
