using HammerdeckWin.Platform;

namespace HammerdeckWin.Bridge;

// The usage_stats desktop widget (macOS: UsageWidgetPanel.swift). The feature
// hands over plain snapshot data; the host renders it.
public sealed partial class Native
{
    private void InstallUsageWidget(Dictionary<string, NativeImpl> b)
    {
        b["usage_widget_show"] = a => Track(_widgets.ShowUsageWidget((int)a.OptNum(0, 1)));
        b["usage_widget_set"] = a =>
        {
            if (_resources.TryGetValue(a.Int(0), out var r) && r is IUsageWidget widget) widget.SetData(a[1]);
            return null;
        };
    }
}
