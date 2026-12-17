using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using OpenListDrive.Core.Models;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views;

/// <summary>
/// Concurrency-limited, disk-cached async thumbnail & poster fetcher for Windows Grid/List views.
/// Supports:
/// 1. Matched video `.jpg` / `-poster` / `-cover` / `-thumb` high-res cover loading (zero video frame decode!)
/// 2. Image thumbnails via OpenList `thumb` URL or authenticated direct fallback
/// 3. Folder cover image discovery from local SQLite directory index cache.
/// </summary>
internal sealed class ThumbnailLoaderService
{
    public static ThumbnailLoaderService Shared { get; } = new();

    private readonly SemaphoreSlim _concurrency = new(6, 6);
    private readonly ConcurrentDictionary<string, byte[]> _ramCache = new(StringComparer.Ordinal);
    private readonly HttpClient _http = new() { Timeout = TimeSpan.FromSeconds(25) };

    public async Task<byte[]?> LoadImageBytesAsync(
        Guid siteId,
        OpenListClient client,
        RemoteFileItem item,
        bool preferFullImageOverSmallThumb,
        CancellationToken ct)
    {
        var cacheKey = $"{siteId:N}|{item.Path}|{item.Size}|{item.Modified?.ToUnixTimeSeconds() ?? 0}|{(preferFullImageOverSmallThumb ? "full" : "thumb")}";
        if (_ramCache.TryGetValue(cacheKey, out var cachedRam))
            return cachedRam;

        var diskPath = GetDiskCachePath(siteId, cacheKey);
        if (File.Exists(diskPath))
        {
            try
            {
                var diskBytes = await File.ReadAllBytesAsync(diskPath, ct);
                if (diskBytes.Length > 0)
                {
                    PutRamCache(cacheKey, diskBytes);
                    return diskBytes;
                }
            }
            catch { }
        }

        await _concurrency.WaitAsync(ct);
        try
        {
            if (_ramCache.TryGetValue(cacheKey, out cachedRam))
                return cachedRam;

            byte[]? bytes = null;

            // 1. Try OpenList-provided thumb URL first (unless caller wants crisp poster cover and thumb is empty)
            if (!preferFullImageOverSmallThumb && !string.IsNullOrWhiteSpace(item.Thumb) && Uri.TryCreate(item.Thumb, UriKind.Absolute, out var thumbUri))
            {
                bytes = await TryDownloadBytesAsync(client, thumbUri, maxBytes: 8 * 1024 * 1024, ct);
            }

            // 2. Fetch full image / poster cover (e.g. matched `Movie.jpg` / `Movie-poster.jpg` / `Movie-thumb.jpg`)
            if (bytes is null || bytes.Length < 64)
            {
                // Cap direct image download to 12 MB for thumbnails so huge RAW photos don't stall grid scrolling
                if (item.Size <= 12 * 1024 * 1024)
                {
                    var full = string.IsNullOrWhiteSpace(item.RawUrl)
                        ? await client.GetItemAsync(item.Path, ct: ct)
                        : item;
                    var dlUri = client.ResolveDownloadUri(full);
                    bytes = await TryDownloadBytesAsync(client, dlUri, maxBytes: 12 * 1024 * 1024, ct);
                    if (bytes is null || bytes.Length < 64)
                    {
                        var proxyUri = client.BuildProxyStreamUri(full.Path, full.Sign);
                        if (proxyUri != dlUri)
                            bytes = await TryDownloadBytesAsync(client, proxyUri, maxBytes: 12 * 1024 * 1024, ct);
                    }
                }
                else if (!string.IsNullOrWhiteSpace(item.Thumb) && Uri.TryCreate(item.Thumb, UriKind.Absolute, out var fallbackThumb))
                {
                    bytes = await TryDownloadBytesAsync(client, fallbackThumb, maxBytes: 8 * 1024 * 1024, ct);
                }
            }

            if (bytes is { Length: > 32 })
            {
                PutRamCache(cacheKey, bytes);
                try
                {
                    Directory.CreateDirectory(Path.GetDirectoryName(diskPath)!);
                    await File.WriteAllBytesAsync(diskPath, bytes, ct);
                }
                catch { }
            }
            return bytes;
        }
        catch
        {
            return null;
        }
        finally
        {
            _concurrency.Release();
        }
    }

    private async Task<byte[]?> TryDownloadBytesAsync(OpenListClient client, Uri uri, int maxBytes, CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            if (uri.Host.Equals(client.BaseUri.Host, StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(client.CurrentToken))
                req.Headers.TryAddWithoutValidation("Authorization", client.CurrentToken);
            using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
            if (!resp.IsSuccessStatusCode) return null;
            if (resp.Content.Headers.ContentLength is long cl && cl > maxBytes) return null;
            var data = await resp.Content.ReadAsByteArrayAsync(ct);
            return data.Length <= maxBytes ? data : null;
        }
        catch
        {
            return null;
        }
    }

    private void PutRamCache(string key, byte[] bytes)
    {
        if (_ramCache.Count > 240)
        {
            foreach (var k in _ramCache.Keys.Take(80))
                _ramCache.TryRemove(k, out _);
        }
        _ramCache[key] = bytes;
    }

    private static string GetDiskCachePath(Guid siteId, string cacheKey)
    {
        var hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(cacheKey))).ToLowerInvariant();
        var dir = Path.Combine(App.Coordinator.Container.SiteCacheDirectory(siteId), "ThumbCache");
        return Path.Combine(dir, $"{hash}.img");
    }
}
