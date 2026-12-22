using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

public sealed class SettingsTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("hd-settings-").FullName;
    private string File_ => Path.Combine(_dir, "settings.json");

    public void Dispose() => Directory.Delete(_dir, recursive: true);

    [Fact]
    public void An_edit_made_while_running_is_read_and_survives_the_next_set()
    {
        var s = new JsonSettings(File_);
        s.Set("a", true);
        File.WriteAllText(File_, """{ "a": true, "dir": "D:/usage" }""");
        s.Load();
        Assert.Equal("D:/usage", s.Get("dir"));
        s.Set("a", false);
        Assert.Equal("D:/usage", new JsonSettings(File_).Get("dir"));
    }

    [Theory]
    [InlineData("""{ "a": 1, """)]
    [InlineData("[1, 2]")]
    [InlineData("")]
    public void A_broken_file_gives_defaults_and_is_kept_aside(string broken)
    {
        File.WriteAllText(File_, broken);
        var s = new JsonSettings(File_);
        Assert.NotNull(s.LoadError);
        Assert.Null(s.Get("a"));
        s.Set("b", 2L);      // rewrites settings.json
        Assert.Equal(2L, new JsonSettings(File_).Get("b"));
        Assert.Equal(broken, File.ReadAllText(s.BadCopy!));
    }

    [Fact]
    public void A_broken_edit_leaves_the_running_settings_alone()
    {
        var s = new JsonSettings(File_);
        s.Set("a", 1L);
        File.WriteAllText(File_, "{ oops");
        s.Load();
        Assert.NotNull(s.LoadError);
        Assert.Equal(1L, s.Get("a"));
        File.WriteAllText(File_, """{ "a": 3 }""");
        s.Load();
        Assert.Null(s.LoadError);
        Assert.Equal(3L, s.Get("a"));
    }

    [Fact]
    public void A_file_that_cannot_even_be_copied_is_not_overwritten()
    {
        File.WriteAllText(File_, """{ "a": 1 }""");
        JsonSettings s;
        using (new FileStream(File_, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) s = new JsonSettings(File_);
        Assert.NotNull(s.LoadError);
        s.Set("b", 2L);
        Assert.Equal("""{ "a": 1 }""", File.ReadAllText(File_));
    }

    [Fact]
    public void Trailing_commas_and_comments_are_fine()
    {
        File.WriteAllText(File_, "{\n  // mine\n  \"a\": 1,\n}");
        var s = new JsonSettings(File_);
        Assert.Null(s.LoadError);
        Assert.Equal(1L, s.Get("a"));
    }
}
