using System.Text.Json;
using System.Text.RegularExpressions;
using OpenListDrive.Core.Media;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.SDK;

namespace OpenListDrive.App.Views;

public sealed class PhotoAlbumSource
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N");
    public Guid SiteId { get; set; }
    public string RemotePath { get; set; } = "/";
    public string Title { get; set; } = "";
    public DateTimeOffset? LastScannedAt { get; set; }
}

public sealed class PhotoAssetItem
{
    public string Id { get; set; } = "";
    public Guid SiteId { get; set; }
    public string SourceId { get; set; } = "";
    public string RemotePath { get; set; } = "";
    public string ParentDir { get; set; } = "/";
    public string Name { get; set; } = "";
    public long Size { get; set; }
    public bool IsVideo { get; set; }
    public bool IsLivePhoto { get; set; }
    public string? PairedVideoPath { get; set; }
    public DateTimeOffset TakenAt { get; set; }
    public DateTimeOffset? Modified { get; set; }
    public string Sign { get; set; } = "";
    public string Thumb { get; set; } = "";
    public string? Provider { get; set; }
    public bool IsFavorite { get; set; }
    public int PixelWidth { get; set; }
    public int PixelHeight { get; set; }
    public string? CameraSummary { get; set; }
    public string? LensModel { get; set; }
    public string? ExposureSummary { get; set; }
    public double? GpsLatitude { get; set; }
    public double? GpsLongitude { get; set; }
    public bool ExifChecked { get; set; }

    public RemoteFileItem ToRemoteFileItem() => new(
        Name: Name,
        Path: RemotePath,
        ParentPath: ParentDir,
        Size: Size,
        IsDir: false,
        Modified: Modified,
        Created: Modified,
        Sign: Sign,
        Thumb: Thumb,
        Provider: Provider);
}

internal sealed class PhotoLibrarySnapshot
{
    public List<PhotoAlbumSource> Sources { get; set; } = [];
    public List<PhotoAssetItem> Assets { get; set; } = [];
}

/// <summary>
/// Native Windows Cloud Photos Library Engine (feature parity with macOS PhotoLibraryService):
/// manages multiple album roots, incremental scanning, Live Photo pairing, 64 KiB Range EXIF extraction, and JSON persistence.
/// </summary>
public sealed class PhotoLibraryService
{
    private static readonly Regex FilenameDateRegex = new(
        @"(?:^|[^0-9])((?:19|20)[0-9]{2})[-_.]?([01][0-9])[-_.]?([0-3][0-9])(?:[ T_.-]+([0-2][0-9])[-_.]?([0-5][0-9])[-_.]?([0-5][0-9]))?(?:[^0-9]|$)",
        RegexOptions.Compiled);

    private readonly string _storePath;
    private readonly SemaphoreSlim _ioLock = new(1, 1);
    private CancellationTokenSource? _scanCts;

    public List<PhotoAlbumSource> Sources { get; private set; } = [];
    public List<PhotoAssetItem> Assets { get; private set; } = [];
    public bool IsScanning { get; private set; }
    public string ScanStatus { get; private set; } = "";

    public event Action? Changed;

    public PhotoLibraryService(string rootDir)
    {
        Directory.CreateDirectory(rootDir);
        _storePath = Path.Combine(rootDir, "photos-library.json");
        LoadFromDisk();
    }

    private void LoadFromDisk()
    {
        try
        {
            if (!File.Exists(_storePath)) return;
            var json = File.ReadAllText(_storePath);
            var snap = JsonSerializer.Deserialize<PhotoLibrarySnapshot>(json);
            if (snap is not null)
            {
                Sources = snap.Sources ?? [];
                Assets = (snap.Assets ?? []).OrderByDescending(a => a.TakenAt).ToList();
            }
        }
        catch { }
    }

    private async Task SaveToDiskAsync()
    {
        await _ioLock.WaitAsync();
        try
        {
            var snap = new PhotoLibrarySnapshot { Sources = Sources.ToList(), Assets = Assets.ToList() };
            var tmp = _storePath + ".tmp";
            var json = JsonSerializer.Serialize(snap);
            await File.WriteAllTextAsync(tmp, json);
            File.Move(tmp, _storePath, overwrite: true);
        }
        catch { }
        finally { _ioLock.Release(); }
    }

    public async Task AddSourceAndScanAsync(Guid siteId, string remotePath, string title, OpenListClient client)
    {
        var norm = OpenListPath.Normalize(remotePath);
        var existing = Sources.FirstOrDefault(s => s.SiteId == siteId && s.RemotePath.Equals(norm, StringComparison.OrdinalIgnoreCase));
        if (existing is null)
        {
            existing = new PhotoAlbumSource
            {
                SiteId = siteId,
                RemotePath = norm,
                Title = string.IsNullOrWhiteSpace(title) ? OpenListPath.Basename(norm) : title
            };
            Sources.Add(existing);
            await SaveToDiskAsync();
            Changed?.Invoke();
        }
        await ScanSourceAsync(existing, client);
    }

    public async Task RemoveSourceAsync(string sourceId)
    {
        Sources.RemoveAll(s => s.Id == sourceId);
        Assets.RemoveAll(a => a.SourceId == sourceId);
        await SaveToDiskAsync();
        Changed?.Invoke();
    }

    public async Task ToggleFavoriteAsync(string assetId)
    {
        var item = Assets.FirstOrDefault(a => a.Id == assetId);
        if (item is null) return;
        item.IsFavorite = !item.IsFavorite;
        await SaveToDiskAsync();
        Changed?.Invoke();
    }

    public void CancelScan() => _scanCts?.Cancel();

    public async Task ScanSourceAsync(PhotoAlbumSource source, OpenListClient client)
    {
        _scanCts?.Cancel();
        _scanCts = new CancellationTokenSource();
        var ct = _scanCts.Token;

        IsScanning = true;
        ScanStatus = $"正在扫描 {source.Title}…";
        Changed?.Invoke();

        var existingById = Assets.ToDictionary(a => a.Id, StringComparer.Ordinal);
        var discovered = new Dictionary<string, PhotoAssetItem>(StringComparer.Ordinal);
        var movByStem = new Dictionary<string, RemoteFileItem>(StringComparer.OrdinalIgnoreCase);
        var queue = new Queue<string>();
        var visited = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { source.RemotePath };
        queue.Enqueue(source.RemotePath);

        try
        {
            int scannedDirs = 0;
            while (queue.Count > 0 && !ct.IsCancellationRequested)
            {
                var dir = queue.Dequeue();
                scannedDirs++;
                int page = 1;
                while (!ct.IsCancellationRequested)
                {
                    var listing = await client.ListDirectoryAsync(dir, page: page, perPage: 100, refresh: false, ct: ct);
                    foreach (var item in listing.Items)
                    {
                        if (item.IsDir)
                        {
                            if (!item.Name.StartsWith('.') && !item.Name.StartsWith('@') && visited.Add(item.Path))
                                queue.Enqueue(item.Path);
                            continue;
                        }

                        var isPhoto = MediaSidecarMatcher.IsPosterImageFileName(item.Name);
                        var isVideo = MediaSidecarMatcher.IsVideoFileName(item.Name);
                        if (!isPhoto && !isVideo) continue;

                        if (isVideo && Path.GetExtension(item.Name).Equals(".mov", StringComparison.OrdinalIgnoreCase) && item.Size is > 0 and <= 18 * 1024 * 1024)
                        {
                            var stemKey = $"{dir}|{Path.GetFileNameWithoutExtension(item.Name)}";
                            movByStem[stemKey] = item;
                        }

                        var id = $"{source.SiteId:N}::{item.Path}";
                        existingById.TryGetValue(id, out var prev);
                        var taken = (prev?.ExifChecked == true ? prev.TakenAt : (DateTimeOffset?)null)
                            ?? ParseDateFromFilename(item.Name)
                            ?? item.Modified
                            ?? DateTimeOffset.UtcNow;

                        discovered[id] = new PhotoAssetItem
                        {
                            Id = id,
                            SiteId = source.SiteId,
                            SourceId = source.Id,
                            RemotePath = item.Path,
                            ParentDir = dir,
                            Name = item.Name,
                            Size = item.Size,
                            IsVideo = isVideo,
                            TakenAt = taken,
                            Modified = item.Modified,
                            Sign = item.Sign,
                            Thumb = item.Thumb,
                            Provider = item.Provider ?? listing.Provider,
                            IsFavorite = prev?.IsFavorite ?? false,
                            PixelWidth = prev?.PixelWidth ?? 0,
                            PixelHeight = prev?.PixelHeight ?? 0,
                            CameraSummary = prev?.CameraSummary,
                            LensModel = prev?.LensModel,
                            ExposureSummary = prev?.ExposureSummary,
                            GpsLatitude = prev?.GpsLatitude,
                            GpsLongitude = prev?.GpsLongitude,
                            ExifChecked = prev?.ExifChecked ?? false
                        };
                    }

                    if (listing.Items.Count < 100 || page * 100 >= listing.Total) break;
                    page++;
                }

                if (scannedDirs % 3 == 0 || queue.Count == 0)
                {
                    ScanStatus = $"已扫描 {scannedDirs} 个目录 · 发现 {discovered.Count} 项媒体…";
                    Changed?.Invoke();
                }
            }

            // Pair Live Photos (same folder & stem .mov <= 18MB)
            var pairedMovIds = new HashSet<string>(StringComparer.Ordinal);
            foreach (var asset in discovered.Values.Where(a => !a.IsVideo))
            {
                var stemKey = $"{asset.ParentDir}|{Path.GetFileNameWithoutExtension(asset.Name)}";
                if (movByStem.TryGetValue(stemKey, out var mov))
                {
                    asset.IsLivePhoto = true;
                    asset.PairedVideoPath = mov.Path;
                    pairedMovIds.Add($"{source.SiteId:N}::{mov.Path}");
                }
            }

            var keepOthers = Assets.Where(a => a.SourceId != source.Id).ToList();
            var freshList = discovered.Values.Where(a => !pairedMovIds.Contains(a.Id)).ToList();
            Assets = keepOthers.Concat(freshList).OrderByDescending(a => a.TakenAt).ToList();
            source.LastScannedAt = DateTimeOffset.UtcNow;
            await SaveToDiskAsync();
            ScanStatus = $"扫描完成：共 {Assets.Count} 项";
        }
        catch (OperationCanceledException)
        {
            ScanStatus = "扫描已暂停";
        }
        catch (Exception ex)
        {
            ScanStatus = $"扫描中断：{ex.Message}";
        }
        finally
        {
            IsScanning = false;
            Changed?.Invoke();
        }
    }

    public async Task<PhotoAssetItem> EnsureExifLoadedAsync(PhotoAssetItem asset, OpenListClient client, CancellationToken ct)
    {
        if (asset.IsVideo || asset.ExifChecked) return asset;
        try
        {
            var full = string.IsNullOrEmpty(asset.Sign)
                ? await client.GetItemAsync(asset.RemotePath, ct: ct)
                : asset.ToRemoteFileItem();
            var uri = client.BuildProxyStreamUri(full.Path, full.Sign);
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            req.Headers.Range = new System.Net.Http.Headers.RangeHeaderValue(0, 65535);
            if (!string.IsNullOrEmpty(client.CurrentToken))
                req.Headers.TryAddWithoutValidation("Authorization", client.CurrentToken);

            using var resp = await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
            if (resp.IsSuccessStatusCode)
            {
                var buf = new byte[65536];
                await using var stream = await resp.Content.ReadAsStreamAsync(ct);
                int totalRead = 0;
                while (totalRead < buf.Length)
                {
                    int n = await stream.ReadAsync(buf.AsMemory(totalRead, buf.Length - totalRead), ct);
                    if (n <= 0) break;
                    totalRead += n;
                }
                var exif = PhotoExifReader.ParseFromHeaderBytes(buf.AsSpan(0, totalRead));
                asset.ExifChecked = true;
                if (exif.TakenAt.HasValue) asset.TakenAt = exif.TakenAt.Value;
                if (exif.PixelWidth > 0) { asset.PixelWidth = exif.PixelWidth; asset.PixelHeight = exif.PixelHeight; }
                asset.CameraSummary = exif.CameraSummary;
                asset.LensModel = exif.LensModel;
                asset.ExposureSummary = exif.ExposureSummary;
                asset.GpsLatitude = exif.GpsLatitude;
                asset.GpsLongitude = exif.GpsLongitude;
                await SaveToDiskAsync();
            }
        }
        catch { }
        return asset;
    }

    private static DateTimeOffset? ParseDateFromFilename(string name)
    {
        var m = FilenameDateRegex.Match(name);
        if (!m.Success) return null;
        if (!int.TryParse(m.Groups[1].Value, out int y) ||
            !int.TryParse(m.Groups[2].Value, out int mo) || mo is < 1 or > 12 ||
            !int.TryParse(m.Groups[3].Value, out int d) || d is < 1 or > 31)
            return null;
        int hh = m.Groups[4].Success && int.TryParse(m.Groups[4].Value, out var h) && h <= 23 ? h : 12;
        int mm = m.Groups[5].Success && int.TryParse(m.Groups[5].Value, out var mn) && mn <= 59 ? mn : 0;
        int ss = m.Groups[6].Success && int.TryParse(m.Groups[6].Value, out var sc) && sc <= 59 ? sc : 0;
        try { return new DateTimeOffset(y, mo, d, hh, mm, ss, TimeZoneInfo.Local.GetUtcOffset(DateTime.Now)); }
        catch { return null; }
    }
}
