using HammerdeckWin.Bridge;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

public class BridgeTests
{
    private static (LuaHost Lua, ListLog Log) NewHost(Dictionary<string, NativeImpl>? natives = null)
    {
        var log = new ListLog();
        var lua = new LuaHost(log);
        lua.InstallNative(natives ?? new Dictionary<string, NativeImpl>());
        return (lua, log);
    }

    [Fact]
    public void Values_round_trip_between_lua_and_csharp()
    {
        object? seen = null;
        var (lua, _) = NewHost(new()
        {
            ["echo"] = a => { seen = a[0]; return a[0]; },
        });
        using (lua)
        {
            var back = lua.Eval("""
                local t = native.echo({ name = "Code", n = 3, x = 1.5, ok = true, list = { "a", "b" } })
                return t.name .. "|" .. t.n .. "|" .. t.x .. "|" .. tostring(t.ok) .. "|" .. #t.list .. t.list[2]
                """);
            Assert.Equal("Code|3|1.5|true|2b", back);

            var d = Assert.IsType<Dictionary<string, object?>>(seen);
            Assert.Equal(3L, d["n"]);
            Assert.Equal(1.5, d["x"]);
            Assert.Equal(new List<object?> { "a", "b" }, d["list"]);
        }
    }

    [Fact]
    public void A_native_exception_becomes_a_lua_error_naming_the_native()
    {
        var (lua, _) = NewHost(new() { ["boom"] = _ => throw new InvalidOperationException("nope") });
        using (lua)
        {
            var msg = lua.Eval("local ok, err = pcall(native.boom); return err");
            Assert.Contains("native.boom: nope", (string)msg!);
        }
    }

    [Fact]
    public void A_missing_native_reads_as_nil_and_is_logged_once()
    {
        var (lua, log) = NewHost();
        using (lua)
        {
            Assert.Equal("nil", lua.Eval("return type(native.bind_hotkey)"));
            lua.Eval("return type(native.bind_hotkey)");
            Assert.Single(log.Lines, l => l.Contains("native.bind_hotkey is not implemented"));
        }
    }

    [Fact]
    public void Os_rename_replaces_an_existing_file_like_posix()
    {
        var dir = Directory.CreateTempSubdirectory("hd-rename-").FullName.Replace('\\', '/');
        File.WriteAllText(dir + "/a.tmp", "new");
        File.WriteAllText(dir + "/a.csv", "old");
        var (lua, _) = NewHost();
        using (lua)
        {
            Assert.Equal(true, lua.Eval($"return os.rename('{dir}/a.tmp', '{dir}/a.csv')"));
        }
        Assert.Equal("new", File.ReadAllText(dir + "/a.csv"));
        Assert.False(File.Exists(dir + "/a.tmp"));
    }

    [Fact]
    public void Os_rename_waits_out_a_program_that_holds_the_target_for_a_moment()
    {
        var dir = Directory.CreateTempSubdirectory("hd-rename-").FullName.Replace('\\', '/');
        File.WriteAllText(dir + "/a.tmp", "new");
        File.WriteAllText(dir + "/a.csv", "old");
        var (lua, _) = NewHost();
        using (lua)
        {
            var held = new FileStream(dir + "/a.csv", FileMode.Open, FileAccess.Read, FileShare.Read);
            var release = new Thread(() => { Thread.Sleep(20); held.Dispose(); });
            release.Start();
            Assert.Equal(true, lua.Eval($"return os.rename('{dir}/a.tmp', '{dir}/a.csv')"));
            release.Join();
        }
        Assert.Equal("new", File.ReadAllText(dir + "/a.csv"));
    }

    [Fact]
    public void Shell_outs_are_withdrawn()
    {
        var (lua, _) = NewHost();
        using (lua)
        {
            var msg = (string)lua.Eval("local ok, err = pcall(io.popen, 'dir'); return err")!;
            Assert.Contains("ctx.run", msg);
        }
    }

    [Theory]
    [InlineData(@"C:\Program Files\Google\Chrome\Application\chrome.exe", "Google Chrome", "Google Chrome")]
    [InlineData(@"C:\Users\me\AppData\Local\Programs\Microsoft VS Code\Code.exe", "Visual Studio Code", "Code")]
    [InlineData(@"C:\Windows\SystemApps\LockApp\LockApp.exe", "LockApp.exe", "loginwindow")]
    [InlineData(@"C:\Office\EXCEL.EXE", "Microsoft Excel", "Microsoft Excel")]
    [InlineData(@"C:\tools\thing.exe", null, "thing")]
    public void App_names_match_what_features_key_on(string exe, string? description, string expected)
    {
        Assert.Equal(expected, AppIdentity.NameFor(exe, description));
    }

    [Theory]
    [InlineData("zh-CN", "zh-Hans")]
    [InlineData("zh-Hans-CN", "zh-Hans")]
    [InlineData("zh-TW", "en")]
    [InlineData("en-US", "en")]
    public void Locale_maps_to_a_catalog_code(string culture, string expected)
    {
        Assert.Equal(expected, Native.Locale(new System.Globalization.CultureInfo(culture)));
    }
}
