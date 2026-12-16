using System.Collections.Concurrent;
using Fsp;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.VirtualDisk;

public enum VirtualMountBackend { WinFspNative }

public sealed record ActiveVirtualMount(
    VirtualDriveMountConfig Config,
    VirtualMountBackend Backend,
    OpenListVirtualFileSystem FileSystem,
    DateTimeOffset MountedAt,
    string StatusMessage);

/// <summary>
/// Manages multiple concurrent REAL Windows Virtual Disk drive letters (O:, P:, Q:, R:, X:) via official Microsoft-signed WinFsp (`Fsp.FileSystemHost`).
/// - Actually registers and mounts real OS drive letters visible in "此电脑" (This PC)!
/// - Verifies `Directory.Exists($"{letter}:\\")` before reporting mount success — NEVER lies about a mount or redirects Explorer to OneDrive!
/// - When WinFsp is not installed, explicitly instructs the user and supports one-click `winget install WinFsp.WinFsp`.
/// - Cleanly unmounts all virtual drives on app exit or uninstall.
/// </summary>
public sealed class VirtualDriveManager : IDisposable
{
    private readonly MetadataDatabase _db;
    private readonly AppDataContainer _container;
    private readonly Func<Guid, OpenListClient?> _clientResolver;
    private readonly Func<Guid, SiteProfile?> _siteResolver;
    private readonly ConcurrentDictionary<Guid, (ActiveVirtualMount Mount, FileSystemHost Host)> _mounts = new();
    private WinFspRuntime? _winFsp;

    public bool IsWinFspAvailable => _winFsp is not null || WinFspLocator.IsWinFspInstalled();
    public string? WinFspVersion { get; private set; }
    public event Action? MountsChanged;
    public event Action<CloudActivityEvent>? ActivityRecorded;
    public Func<string, Guid, string, TransferOrigin, string?, bool, Func<RemoteFileItem?, Task>?, Task>? EnqueueUploadTaskAsync { get; set; }

    public VirtualDriveManager(
        MetadataDatabase db,
        AppDataContainer container,
        Func<Guid, OpenListClient?> clientResolver,
        Func<Guid, SiteProfile?> siteResolver)
    {
        _db = db;
        _container = container;
        _clientResolver = clientResolver;
        _siteResolver = siteResolver;
        RefreshWinFspDetection();
    }

    public void RefreshWinFspDetection()
    {
        if (_winFsp is not null) return;
        _winFsp = WinFspRuntime.TryLoad(out var ver);
        WinFspVersion = ver;
    }

    public IReadOnlyList<ActiveVirtualMount> ActiveMounts => _mounts.Values.Select(x => x.Mount).OrderBy(m => m.Config.DriveLetter).ToList();
    public IEnumerable<char> MountedDriveLetters => _mounts.Values.Select(x => x.Mount.Config.DriveLetter);
    public bool IsMounted(Guid mountId) => _mounts.ContainsKey(mountId);

    public static IReadOnlyList<char> GetAvailableDriveLetters()
    {
        var used = DriveInfo.GetDrives().Select(d => char.ToUpperInvariant(d.Name[0])).ToHashSet();
        var preferred = "OPQRSTUVWXYZNMKJIHGFE";
        return preferred.Where(c => !used.Contains(c)).ToList();
    }

    public async Task<ActiveVirtualMount> MountAsync(VirtualDriveMountConfig config, CancellationToken ct = default)
    {
        RefreshWinFspDetection();
        if (!IsWinFspAvailable)
        {
            throw new InvalidOperationException(
                "尚未检测到官方已签名 WinFsp 虚拟磁盘驱动。请先点击页面右上角「一键安装官方 WinFsp」或运行 `winget install WinFsp.WinFsp`，安装完成后即可挂载真实盘符。");
        }

        var letter = char.ToUpperInvariant(config.DriveLetter);
        if (letter < 'D' || letter > 'Z')
            throw new ArgumentException($"盘符 {letter}: 不受支持，请选择 D: 至 Z:");

        if (_mounts.Values.Any(m => char.ToUpperInvariant(m.Mount.Config.DriveLetter) == letter && m.Mount.Config.Id != config.Id))
            throw new InvalidOperationException($"盘符 {letter}: 已被另一个 OpenList 虚拟磁盘挂载");

        if (OperatingSystem.IsWindows() && Directory.Exists($"{letter}:\\"))
            throw new InvalidOperationException($"系统盘符 {letter}: 已被占用，请选择其他空闲盘符");

        var client = _clientResolver(config.SiteId)
            ?? throw new InvalidOperationException("目标 OpenList 站点尚未连接");

        var vfs = new OpenListVirtualFileSystem(config, client, _db, _container)
        {
            EnqueueUploadTaskAsync = EnqueueUploadTaskAsync
        };
        vfs.ActivityRecorded += ev => ActivityRecorded?.Invoke(ev);
        var adapter = new OpenListWinFspAdapter(vfs);
        var host = new FileSystemHost(adapter);

        var mountPoint = $"{letter}:";
        var status = host.Mount(mountPoint, Synchronized: true);
        if (status != 0)
        {
            host.Dispose();
            vfs.Dispose();
            throw new InvalidOperationException($"WinFsp 挂载盘符 {letter}: 失败（NTSTATUS = 0x{status:X8}）。请确认官方 WinFsp 服务已正常运行且盘符未被占用。");
        }

        // Verify the OS drive actually materialized before reporting success!
        var materialized = false;
        for (var i = 0; i < 15; i++)
        {
            if (Directory.Exists($"{letter}:\\")) { materialized = true; break; }
            await Task.Delay(120, ct);
        }

        if (!materialized)
        {
            try { host.Unmount(); host.Dispose(); } catch { }
            vfs.Dispose();
            throw new InvalidOperationException($"WinFsp 挂载返回成功，但系统未能检测到盘符 {letter}:\\，已自动回滚挂载。");
        }

        var active = new ActiveVirtualMount(
            config,
            VirtualMountBackend.WinFspNative,
            vfs,
            DateTimeOffset.UtcNow,
            $"WinFsp {WinFspVersion ?? ""} 虚拟磁盘运行中 ({letter}:\\ → {config.RemoteRootPath})");

        _mounts[config.Id] = (active, host);
        await _db.SaveVirtualDriveMountAsync(config, ct);
        MountsChanged?.Invoke();
        DiagnosticLogger.Shared.Info("VirtualDisk", $"Mounted genuine WinFsp virtual drive {letter}:\\ -> {config.RemoteRootPath}");
        return active;
    }

    public async Task UnmountAsync(Guid mountId, CancellationToken ct = default)
    {
        if (!_mounts.TryRemove(mountId, out var entry)) return;
        try
        {
            await Task.Run(() =>
            {
                try { entry.Host.Unmount(); } catch { }
                try { entry.Host.Dispose(); } catch { }
            }, ct);
        }
        finally
        {
            entry.Mount.FileSystem.Dispose();
            MountsChanged?.Invoke();
            DiagnosticLogger.Shared.Info("VirtualDisk", $"Unmounted WinFsp virtual drive {entry.Mount.Config.DriveLetter}:\\");
        }
    }

    public void Dispose()
    {
        foreach (var id in _mounts.Keys.ToList())
            UnmountAsync(id).GetAwaiter().GetResult();
        _winFsp?.Dispose();
    }
}
