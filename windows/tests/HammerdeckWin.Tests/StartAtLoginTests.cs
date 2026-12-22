using HammerdeckWin.Platform;
using Microsoft.Win32;

namespace HammerdeckWin.Tests;

// Runs against a throwaway HKCU key, never the real Run key.
public sealed class StartAtLoginTests : IDisposable
{
    private const string Command = "\"C:\\apps\\Hammerdeck.exe\"";
    private readonly string _root = @"Software\HammerdeckTests\" + Guid.NewGuid().ToString("N");

    public void Dispose()
    {
        Registry.CurrentUser.DeleteSubKeyTree(_root, throwOnMissingSubKey: false);
        using var parent = Registry.CurrentUser.OpenSubKey(@"Software\HammerdeckTests");
        if (parent is { SubKeyCount: 0 })
            Registry.CurrentUser.DeleteSubKey(@"Software\HammerdeckTests", throwOnMissingSubKey: false);
    }

    private object? RunValue()
    {
        using var key = Registry.CurrentUser.OpenSubKey(_root + @"\Run");
        return key?.GetValue("Hammerdeck");
    }

    [Fact]
    public void Turning_it_on_and_off_writes_and_removes_the_run_entry()
    {
        var login = new StartAtLogin(Command, _root);
        Assert.False(login.Enabled);
        login.Set(true);
        Assert.True(login.Enabled);
        Assert.Equal(Command, RunValue());
        login.Set(false);
        Assert.False(login.Enabled);
        Assert.Null(RunValue());
        login.Set(false);   // already off: not an error
    }

    [Fact]
    public void An_entry_for_another_copy_reads_as_off_and_is_replaced()
    {
        new StartAtLogin("\"C:\\old\\Hammerdeck.exe\"", _root).Set(true);
        var login = new StartAtLogin(Command, _root);
        Assert.False(login.Enabled);
        login.Set(true);
        Assert.Equal(Command, RunValue());
    }

    [Fact]
    public void Task_Manager_disabling_it_reads_as_off_until_turned_on_again()
    {
        var login = new StartAtLogin(Command, _root);
        login.Set(true);
        using (var approved = Registry.CurrentUser.CreateSubKey(_root + @"\Explorer\StartupApproved\Run"))
        {
            approved.SetValue("Hammerdeck", new byte[] { 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            Assert.True(login.Enabled);
            approved.SetValue("Hammerdeck", new byte[] { 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            Assert.False(login.Enabled);
        }
        login.Set(true);
        Assert.True(login.Enabled);
    }

    // A "\" before the closing quote would escape it, and sign-in would look for a
    // folder whose name ends in a quote.
    [Theory]
    [InlineData(@"C:\repo\app\")]
    [InlineData(@"C:\repo\app")]
    [InlineData("C:/repo/app/")]
    public void The_app_folder_is_quoted_without_a_trailing_backslash(string app)
    {
        var login = StartAtLogin.ForThisProcess(["--app", app]);
        Assert.EndsWith(" --app \"C:\\repo\\app\"", login.Command);
    }
}
