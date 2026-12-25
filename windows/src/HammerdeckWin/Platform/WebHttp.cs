using System.Net.Http;
using System.Text;

namespace HammerdeckWin.Platform;

/// <summary>The real <see cref="IHttp"/>.</summary>
/// <param name="downloadLimit">For a whole download, 5 minutes when null: the client's own
/// time-out ends once the headers are there, and a transfer that stalls later would never answer.</param>
internal sealed class WebHttp(Action<string> log, TimeSpan? downloadLimit = null) : IHttp
{
    private readonly TimeSpan _downloadLimit = downloadLimit ?? TimeSpan.FromMinutes(5);
    private static readonly HttpClient Client = new() { Timeout = TimeSpan.FromSeconds(60) };

    public IDisposable Get(Uri url, IReadOnlyDictionary<string, string> headers, Action<int, string?> done) => Run(async cancel =>
    {
        int status = 0;
        string? body = null;
        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, url);
            foreach (var (k, v) in headers) request.Headers.TryAddWithoutValidation(k, v);
            using var response = await Client.SendAsync(request, cancel);
            var bytes = await response.Content.ReadAsByteArrayAsync(cancel);
            (status, body) = ((int)response.StatusCode, Encoding.UTF8.GetString(bytes));
        }
        catch (Exception e) when (!cancel.IsCancellationRequested && Expected(e)) { log($"GET {url.Host}: {e.Message}"); }
        done(status, body);
    });

    public IDisposable Download(Uri url, string path, Action<bool> done) => Run(async cancel =>
    {
        bool ok = false;
        var part = path + ".part";
        using var limited = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        limited.CancelAfter(_downloadLimit);
        try
        {
            using (var response = await Client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, limited.Token))
            {
                response.EnsureSuccessStatusCode();
                using var file = File.Create(part);
                await response.Content.CopyToAsync(file, limited.Token);
            }
            File.Move(part, path, overwrite: true);
            ok = true;
        }
        catch (Exception e) when (!cancel.IsCancellationRequested && Expected(e)) { log($"download from {url.Host}: {e.Message}"); }
        finally
        {
            if (!ok) try { File.Delete(part); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
        done(ok);
    });

    // A timeout is an OperationCanceledException too, one that nobody asked for.
    private static bool Expected(Exception e) =>
        e is HttpRequestException or IOException or UnauthorizedAccessException or OperationCanceledException;

    private static IDisposable Run(Func<CancellationToken, Task> work)
    {
        var cancel = new CancellationTokenSource();
        Task.Run(() => work(cancel.Token));
        return new Disposer(cancel.Cancel);
    }
}
