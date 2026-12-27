using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

public sealed class SettingsTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("hd-settings-").FullName;
    private string File_ => Path.Combine(_dir, "settings.json");

    public void Dispose() => Directory.Delete(_dir, recursive: true);

    [Fact]
    public void What_is_not_ours_stays_in_the_file_as_it_is()
    {
        const string theirs = """{"list":[1,{"a":null}],"map":{"x":1.0},"none":null,"big":12345678901234567890}""";
        File.WriteAllText(File_, theirs);
        var s = new JsonSettings(File_);
        Assert.Null(s.Get("map"));
        s.Set("mine", true);
        s.Load();
        s.Set("mine", null);
        using var doc = System.Text.Json.JsonDocument.Parse(File.ReadAllText(File_));
        using var before = System.Text.Json.JsonDocument.Parse(theirs);
        Assert.True(System.Text.Json.JsonElement.DeepEquals(before.RootElement, doc.RootElement), File.ReadAllText(File_));
        Assert.Contains("12345678901234567890", File.ReadAllText(File_));
    }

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
        using (new FileStream(File_, FileMode.Open, FileAccess.Read, FileShare.None)) s.Set("b", 2L);
        Assert.Equal("""{ "a": 1 }""", File.ReadAllText(File_));
        s.Set("c", 3L);      // readable now: what is in it stays, what is new is added
        Assert.Equal([1L, 2L, 3L], Values(new JsonSettings(File_), "a", "b", "c"));
    }

    private static object?[] Values(JsonSettings s, params string[] keys) => keys.Select(s.Get).ToArray();

    [Fact]
    public void An_edit_not_yet_reloaded_survives_a_set()
    {
        var s = new JsonSettings(File_);
        s.Set("sleepAt", "00:30");
        s.Set("old", true);
        File.WriteAllText(File_, """{ "sleepAt": "23:45", "new": 1 }""");
        s.Set("enabled", true);                       // a switch in the tray, say
        Assert.Equal("00:30", s.Get("sleepAt"));      // the edit takes effect with Reload
        s.Load();
        Assert.Equal(["23:45", 1L, true, null], Values(s, "sleepAt", "new", "enabled", "old"));
    }

    [Fact]
    public void An_edit_that_is_only_half_done_is_not_overwritten()
    {
        const string half = """{ "a": 1, "b": """;
        var s = new JsonSettings(File_);
        s.Set("a", 1L);
        File.WriteAllText(File_, half);
        s.Set("c", 3L);
        Assert.Equal(half, File.ReadAllText(File_));
        File.WriteAllText(File_, """{ "a": 1, "b": 2 }""");
        s.Load();
        Assert.Equal([1L, 2L, 3L], Values(s, "a", "b", "c"));
    }

    [Fact]
    public void A_change_that_cannot_be_saved_takes_effect_and_is_saved_later()
    {
        var s = new JsonSettings(File_);
        s.Set("a", 1L);
        s.Set("gone", 1L);
        var failures = new List<string>();
        s.SaveFailed += failures.Add;
        File.SetAttributes(File_, FileAttributes.ReadOnly);
        s.Set("a", 2L);
        s.Set("gone", null);
        Assert.Equal(2L, s.Get("a"));
        Assert.Single(failures);
        File.SetAttributes(File_, FileAttributes.Normal);
        s.Save();
        Assert.Equal([2L, null], Values(new JsonSettings(File_), "a", "gone"));
    }

    [Fact]
    public void A_feature_starts_even_when_its_switch_cannot_be_saved()
    {
        var s = new JsonSettings(File_);
        s.Set("hammerdeck.enabled.usage_stats", false);
        File.SetAttributes(File_, FileAttributes.ReadOnly);
        try
        {
            var log = new ListLog();
            var scheduler = new ManualScheduler();
            using var rt = new HostRuntime(new FakePlatform(_dir), scheduler, s, log, new FakeWidgets(), new FakePanels(), new FakeHttp());
            Assert.True(rt.Boot(Repo.BootFile, Repo.AppDir), string.Join("\n", log.Lines));
            Assert.Equal(0, scheduler.TimerCount);
            rt.SetEnabled("sleep_schedule", true);
            Assert.True(rt.Features().Single(f => f.Id == "sleep_schedule").Enabled);
            Assert.Equal(1, scheduler.TimerCount);
        }
        finally { File.SetAttributes(File_, FileAttributes.Normal); }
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
