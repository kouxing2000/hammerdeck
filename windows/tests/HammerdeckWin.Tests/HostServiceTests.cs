using System.Net;
using System.Text;
using HammerdeckWin.Platform;

namespace HammerdeckWin.Tests;

/// <summary>WebHttp against a server on this machine, and the cache folder's clean-up.</summary>
public sealed class HostServiceTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("hd-http-").FullName;
    private readonly HttpListener _server = new();
    private readonly string _base;
    private readonly ManualResetEventSlim _holdSlow = new();
    private readonly WebHttp _http = new(_ => { });

    public HostServiceTests()
    {
        using (var probe = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0))
        {
            probe.Start();
            _base = $"http://localhost:{((IPEndPoint)probe.LocalEndpoint).Port}/";
        }
        _server.Prefixes.Add(_base);
        _server.Start();
        new Thread(Serve) { IsBackground = true }.Start();
    }

    private void Serve()
    {
        try
        {
            while (true)
            {
                var c = _server.GetContext();
                if (c.Request.Url!.AbsolutePath == "/slow") _holdSlow.Wait(5000);
                if (c.Request.Url!.AbsolutePath == "/stalls")   // the headers and a first part, then nothing
                {
                    c.Response.ContentLength64 = 1000;
                    c.Response.OutputStream.Write(new byte[10]);
                    c.Response.OutputStream.Flush();
                    continue;
                }
                c.Response.StatusCode = c.Request.Url.AbsolutePath == "/missing" ? 404 : 200;
                c.Response.Close(Encoding.UTF8.GetBytes("图片 " + c.Request.Headers["X-Test"]), false);
            }
        }
        catch (Exception e) when (e is HttpListenerException or ObjectDisposedException or InvalidOperationException) { }
    }

    public void Dispose()
    {
        _holdSlow.Set();
        _server.Close();
    }

    private (int, string?) Get(string path)
    {
        var answer = new TaskCompletionSource<(int, string?)>();
        _http.Get(new Uri(_base + path), new Dictionary<string, string> { ["X-Test"] = "1" }, (s, b) => answer.SetResult((s, b)));
        Assert.True(answer.Task.Wait(5000));
        return answer.Task.Result;
    }

    private bool Download(string url, string path, WebHttp? http = null)
    {
        var answer = new TaskCompletionSource<bool>();
        (http ?? _http).Download(new Uri(url), path, answer.SetResult);
        Assert.True(answer.Task.Wait(8000));
        return answer.Task.Result;
    }

    [Fact]
    public void Get_returns_the_status_and_the_text()
    {
        Assert.Equal((200, "图片 1"), Get("page"));
        Assert.Equal(404, Get("missing").Item1);
    }

    [Fact]
    public void A_failed_download_leaves_the_file_that_was_there()
    {
        var path = Path.Combine(_dir, "a.jpg");
        Assert.True(Download(_base + "page", path));
        Assert.Equal("图片 ", File.ReadAllText(path));

        File.WriteAllText(path, "yesterday");
        Assert.False(Download(_base + "missing", path));
        Assert.Equal("yesterday", File.ReadAllText(path));
        Assert.Equal([path], Directory.GetFiles(_dir));
    }

    [Fact]
    public void A_download_that_stalls_gives_up_and_can_be_tried_again()
    {
        var path = Path.Combine(_dir, "a.jpg");
        var http = new WebHttp(_ => { }, TimeSpan.FromSeconds(0.5));
        Assert.False(Download(_base + "stalls", path, http));
        Assert.Empty(Directory.GetFiles(_dir));
        Assert.True(Download(_base + "page", path, http));
    }

    [Fact]
    public void A_call_to_a_hung_shell_is_given_up()
    {
        var log = new List<string>();
        var call = new BoundedCall(TimeSpan.FromSeconds(0.3));
        using var hang = new ManualResetEventSlim();
        Assert.False(call.Run(() => { hang.Wait(); return true; }, log.Add));
        Assert.False(call.Run(() => true, log.Add));   // not one more stuck call per try
        Assert.Equal(2, log.Count);
        hang.Set();
        Assert.True(SpinWait.SpinUntil(() => call.Run(() => true, _ => { }), 5000));
        Assert.False(call.Run(() => throw new FileNotFoundException("no picture"), log.Add));
        Assert.Equal("no picture", log[^1]);
    }

    [Fact]
    public void A_cancelled_request_never_answers()
    {
        bool answered = false;
        var request = _http.Get(new Uri(_base + "slow"), new Dictionary<string, string>(), (_, _) => answered = true);
        Thread.Sleep(100);
        request.Dispose();
        _holdSlow.Set();
        Thread.Sleep(200);
        Assert.False(answered);
    }

    [Fact]
    public void Old_cache_files_are_removed_and_recent_ones_kept()
    {
        string old = Path.Combine(_dir, "old.jpg"), recent = Path.Combine(_dir, "recent.jpg");
        File.WriteAllText(old, "");
        File.WriteAllText(recent, "");
        File.SetLastWriteTime(old, DateTime.Now.AddDays(-31));
        WindowsPlatform.RemoveOldFiles(_dir, days: 30);
        Assert.Equal([recent], Directory.GetFiles(_dir));
    }

    [Fact]
    public void Setting_a_missing_picture_as_wallpaper_fails()
    {
        Assert.False(Wallpaper.Set(_dir + "/none.jpg", primaryOnly: false, _ => { }));
    }

    [Fact]
    public void A_screensaver_is_not_an_app()
    {
        Assert.Equal("loginwindow", AppIdentity.NameFor(@"C:\Windows\System32\scrnsave.scr", "Default Screen Saver"));
    }
}
