using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.CloudFiles;

/// <summary>
/// Live Windows Cloud Files API (CFAPI) Sync Provider handling real Explorer callbacks:
/// - `FETCH_PLACEHOLDERS`: Populates cloud-only file & folder placeholders without downloading content
/// - `FETCH_DATA`: On-demand streaming hydration from OpenList with live Explorer progress (`CfReportProviderProgress`)
/// - `NOTIFY_FILE_CLOSE_COMPLETION`: Detects edits saved by Office/Photoshop/VS Code and auto-uploads back to OpenList
/// - `NOTIFY_DELETE` / `NOTIFY_RENAME`: Propagates Explorer file operations safely to OpenList
/// - Explicit Pin ("始终保留在此设备") & Free Up Space ("释放本地空间" — blocks dehydrating unuploaded edits!)
/// </summary>
public sealed class CloudFilesProvider : IDisposable
{
    private readonly MetadataDatabase _db;
    private readonly Func<Guid, OpenListClient?> _clientResolver;
    private readonly ConcurrentDictionary<Guid, ActiveConnection> _connections = new();

    // Keep delegates pinned for the lifetime of the provider so GC never collects native callback thunks!
    private readonly CfApiNative.CF_CALLBACK _fetchDataDelegate;
    private readonly CfApiNative.CF_CALLBACK _fetchPlaceholdersDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyCloseDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyDeleteDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyRenameDelegate;

    public event Action<string>? ActivityOccurred;

    private sealed class ActiveConnection
    {
        public required CloudSyncRootConfig Config { get; init; }
        public required long ConnectionKey { get; init; }
        public required GCHandle ContextHandle { get; init; }
    }

    public CloudFilesProvider(MetadataDatabase db, Func<Guid, OpenListClient?> clientResolver)
    {
        _db = db;
        _clientResolver = clientResolver;

        _fetchDataDelegate = OnFetchData;
        _fetchPlaceholdersDelegate = OnFetchPlaceholders;
        _notifyCloseDelegate = OnFileCloseCompletion;
        _notifyDeleteDelegate = OnNotifyDelete;
        _notifyRenameDelegate = OnNotifyRename;
    }

    public bool IsConnected(Guid syncRootId) => _connections.ContainsKey(syncRootId);
    public IReadOnlyCollection<Guid> ConnectedRootIds => _connections.Keys.ToList();

    public void ConnectSyncRoot(CloudSyncRootConfig config)
    {
        if (!OperatingSystem.IsWindows())
            throw new PlatformNotSupportedException("Cloud Files API 仅在 Windows 10/11 上可用");

        DisconnectSyncRoot(config.Id);
        Directory.CreateDirectory(config.LocalRootPath);

        var handle = GCHandle.Alloc(config);
        var callbacks = new[]
        {
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.FETCH_DATA, Callback = Marshal.GetFunctionPointerForDelegate(_fetchDataDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.FETCH_PLACEHOLDERS, Callback = Marshal.GetFunctionPointerForDelegate(_fetchPlaceholdersDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NOTIFY_FILE_CLOSE_COMPLETION, Callback = Marshal.GetFunctionPointerForDelegate(_notifyCloseDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NOTIFY_DELETE, Callback = Marshal.GetFunctionPointerForDelegate(_notifyDeleteDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NOTIFY_RENAME, Callback = Marshal.GetFunctionPointerForDelegate(_notifyRenameDelegate) },
            new CfApiNative.CF_CALLBACK_REGISTRATION { Type = CfApiNative.CF_CALLBACK_TYPE.NONE, Callback = IntPtr.Zero }
        };

        var hr = CfApiNative.CfConnectSyncRoot(
            config.LocalRootPath,
            callbacks,
            GCHandle.ToIntPtr(handle),
            CfApiNative.CF_CONNECT_FLAGS.REQUIRE_PROCESS_INFO | CfApiNative.CF_CONNECT_FLAGS.REQUIRE_FULL_FILE_PATH,
            out var key);

        if (hr != CfApiNative.S_OK)
        {
            handle.Free();
            Marshal.ThrowExceptionForHR(hr);
        }

        _connections[config.Id] = new ActiveConnection { Config = config, ConnectionKey = key, ContextHandle = handle };
        DiagnosticLogger.Shared.Info("CloudFiles", $"Connected CFAPI provider for '{config.DisplayName}' (key={key})");

        // Populate root level placeholders asynchronously so Explorer shows folders immediately!
        _ = Task.Run(() => PopulateDirectoryPlaceholdersAsync(config, config.LocalRootPath, config.RemoteRootPath));
    }

    public void DisconnectSyncRoot(Guid syncRootId)
    {
        if (_connections.TryRemove(syncRootId, out var conn))
        {
            try { _ = CfApiNative.CfDisconnectSyncRoot(conn.ConnectionKey); } catch { }
            if (conn.ContextHandle.IsAllocated) conn.ContextHandle.Free();
        }
    }

    public void Dispose()
    {
        foreach (var id in _connections.Keys.ToList())
            DisconnectSyncRoot(id);
    }

    /// <summary>
    /// "Always keep on this device": pins placeholder and triggers immediate full hydration from OpenList.
    /// </summary>
    public static void PinAndHydrateFile(string localFilePath)
    {
        if (!OperatingSystem.IsWindows() || !File.Exists(localFilePath)) return;
        using var handle = OpenPlaceholderHandle(localFilePath);
        _ = CfApiNative.CfSetPinState(handle.DangerousGetHandle(), CfApiNative.CF_PIN_STATE.PINNED, CfApiNative.CF_SET_PIN_FLAGS.NONE, IntPtr.Zero);
        var hr = CfApiNative.CfHydratePlaceholder(handle.DangerousGetHandle(), 0, -1, 0, IntPtr.Zero);
        if (hr != CfApiNative.S_OK) Marshal.ThrowExceptionForHR(hr);
    }

    /// <summary>
    /// "Free up space": safely dehydrates placeholder back to cloud-only ONLY if in-sync (zero unuploaded edits!).
    /// </summary>
    public async Task FreeLocalSpaceSafelyAsync(Guid siteId, string remotePath, string localFilePath)
    {
        if (!OperatingSystem.IsWindows() || !File.Exists(localFilePath)) return;
        var rec = await _db.FetchItemAsync(siteId, remotePath);
        if (rec is not null && rec.HasUnuploadedLocalData)
            throw new InvalidOperationException("该文件包含尚未上传的本地修改，已阻止释放空间以防止数据丢失");

        using var handle = OpenPlaceholderHandle(localFilePath);
        _ = CfApiNative.CfSetPinState(handle.DangerousGetHandle(), CfApiNative.CF_PIN_STATE.UNPINNED, CfApiNative.CF_SET_PIN_FLAGS.NONE, IntPtr.Zero);
        var hr = CfApiNative.CfDehydratePlaceholder(handle.DangerousGetHandle(), 0, -1, 0, IntPtr.Zero);
        if (hr != CfApiNative.S_OK) Marshal.ThrowExceptionForHR(hr);
    }

    /// <summary>
    /// Materializes lightweight cloud-only placeholders in a local CFAPI directory without downloading file contents.
    /// </summary>
    public async Task PopulateDirectoryPlaceholdersAsync(CloudSyncRootConfig config, string localDir, string remoteDir)
    {
        var client = _clientResolver(config.SiteId);
        if (client is null) return;

        DirectoryListing listing;
        try
        {
            var cached = await _db.FetchCachedDirectoryListingAsync(config.SiteId, remoteDir);
            listing = cached?.Listing ?? await client.ListAllEntriesAsync(remoteDir);
            await _db.SaveDirectoryListingAsync(config.SiteId, remoteDir, listing);
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("CloudFiles", $"Populate placeholders failed for {remoteDir}: {ex.Message}");
            return;
        }

        if (listing.Items.Count == 0) return;

        var infos = new CfApiNative.CF_PLACEHOLDER_CREATE_INFO[listing.Items.Count];
        var allocs = new List<IntPtr>(listing.Items.Count * 2);
        try
        {
            for (var i = 0; i < listing.Items.Count; i++)
            {
                var item = listing.Items[i];
                var safeName = WindowsNtfsPathGuard.SanitizeForNtfs(item.Name);
                var namePtr = Marshal.StringToHGlobalUni(safeName);
                var idBytes = Encoding.UTF8.GetBytes(item.Path);
                var idPtr = Marshal.AllocHGlobal(idBytes.Length);
                Marshal.Copy(idBytes, 0, idPtr, idBytes.Length);
                allocs.Add(namePtr);
                allocs.Add(idPtr);

                var mtime = (item.Modified ?? DateTimeOffset.UtcNow).ToFileTime();
                var ctime = (item.Created ?? item.Modified ?? DateTimeOffset.UtcNow).ToFileTime();
                infos[i] = new CfApiNative.CF_PLACEHOLDER_CREATE_INFO
                {
                    RelativeFileName = namePtr,
                    FileIdentity = idPtr,
                    FileIdentityLength = (uint)idBytes.Length,
                    Flags = CfApiNative.CF_PLACEHOLDER_CREATE_FLAGS.MARK_IN_SYNC,
                    FsMetadata = new CfApiNative.CF_FS_METADATA
                    {
                        CreationTime = ctime,
                        LastAccessTime = mtime,
                        LastWriteTime = mtime,
                        ChangeTime = mtime,
                        FileSize = item.IsDir ? 0 : item.Size,
                        FileAttributes = item.IsDir
                            ? (uint)FileAttributes.Directory
                            : (uint)FileAttributes.Normal
                    }
                };
            }
            _ = CfApiNative.CfCreatePlaceholders(localDir, infos, (uint)infos.Length, 0, out _);
        }
        finally
        {
            foreach (var ptr in allocs) Marshal.FreeHGlobal(ptr);
        }
    }

    // MARK: - CFAPI Native Callback Implementations

    private void OnFetchPlaceholders(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var remotePath)) return;
        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;

        _ = Task.Run(async () =>
        {
            await PopulateDirectoryPlaceholdersAsync(config, fullLocalPath, remotePath);
            var opInfo = new CfApiNative.CF_OPERATION_INFO
            {
                StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
                Type = CfApiNative.CF_OPERATION_TYPE.TRANSFER_PLACEHOLDERS,
                ConnectionKey = connKey,
                TransferKey = txKey,
                RequestKey = reqKey
            };
            var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
            {
                ParamSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_PARAMETERS>(),
                PlaceholdersCompletionStatus = CfApiNative.S_OK,
                PlaceholderTotalCount = 0,
                PlaceholderCount = 0
            };
            _ = CfApiNative.CfExecute(in opInfo, ref opParams);
        });
    }

    private void OnFetchData(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out _, out var remotePath)) return;
        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;
        var reqOffset = parameters.RequiredFileOffset;
        var reqLength = parameters.RequiredLength;

        _ = Task.Run(async () =>
        {
            var client = _clientResolver(config.SiteId);
            if (client is null)
            {
                CompleteTransferDataWithError(connKey, txKey, reqKey, reqOffset, reqLength, unchecked((int)0x800704CF)); // ERROR_NETWORK_UNREACHABLE
                return;
            }

            try
            {
                ActivityOccurred?.Invoke($"按需水合下载：{OpenListPath.Basename(remotePath)}");
                var item = await client.GetItemAsync(remotePath);
                const int chunkSize = 256 * 1024;
                var buffer = new byte[chunkSize];
                long transferred = 0;

                while (transferred < reqLength)
                {
                    var toRead = (int)Math.Min(chunkSize, reqLength - transferred);
                    var read = await client.ReadRangeAsync(item, reqOffset + transferred, buffer.AsMemory(0, toRead));
                    if (read <= 0) break;

                    var nativeBuf = Marshal.AllocHGlobal(read);
                    try
                    {
                        Marshal.Copy(buffer, 0, nativeBuf, read);
                        var opInfo = new CfApiNative.CF_OPERATION_INFO
                        {
                            StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
                            Type = CfApiNative.CF_OPERATION_TYPE.TRANSFER_DATA,
                            ConnectionKey = connKey,
                            TransferKey = txKey,
                            RequestKey = reqKey
                        };
                        var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
                        {
                            ParamSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_PARAMETERS>(),
                            CompletionStatus = CfApiNative.S_OK,
                            Buffer = nativeBuf,
                            Offset = reqOffset + transferred,
                            Length = read
                        };
                        _ = CfApiNative.CfExecute(in opInfo, ref opParams);
                    }
                    finally { Marshal.FreeHGlobal(nativeBuf); }

                    transferred += read;
                    _ = CfApiNative.CfReportProviderProgress(connKey, txKey, reqLength, transferred);
                }
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Error("CloudFiles", $"FETCH_DATA failed for {remotePath}: {ex.Message}");
                CompleteTransferDataWithError(connKey, txKey, reqKey, reqOffset, reqLength, unchecked((int)0x80070005));
            }
        });
    }

    private void OnFileCloseCompletion(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var remotePath)) return;
        // Bit 1 of CloseCompletionFlags indicates deleted on close; if file still exists and was modified by Office/VS Code, auto-upload!
        if (!File.Exists(fullLocalPath)) return;

        _ = Task.Run(async () =>
        {
            var client = _clientResolver(config.SiteId);
            if (client is null) return;
            try
            {
                var fi = new FileInfo(fullLocalPath);
                var existing = await _db.FetchItemAsync(config.SiteId, remotePath);
                if (existing is not null && existing.Size == fi.Length && existing.LocalModified.HasValue
                    && Math.Abs((fi.LastWriteTimeUtc - existing.LocalModified.Value.UtcDateTime).TotalSeconds) < 1.5)
                    return;

                ActivityOccurred?.Invoke($"检测到本地编辑，自动上传：{fi.Name}");
                var confirmed = await client.UploadFileStreamAsync(fullLocalPath, remotePath);
                using var h = OpenPlaceholderHandle(fullLocalPath);
                _ = CfApiNative.CfSetInSyncState(h.DangerousGetHandle(), CfApiNative.CF_IN_SYNC_STATE.IN_SYNC, CfApiNative.CF_SET_IN_SYNC_FLAGS.NONE, IntPtr.Zero);
                await _db.UpsertItemAsync(new IndexedFileRecord
                {
                    Id = existing?.Id ?? Guid.NewGuid().ToString(),
                    SiteId = config.SiteId,
                    RemotePath = confirmed.Path,
                    ParentId = "cfapi",
                    Name = confirmed.Name,
                    IsDir = false,
                    Size = confirmed.Size,
                    RemoteModified = confirmed.Modified,
                    LocalModified = new DateTimeOffset(fi.LastWriteTimeUtc, TimeSpan.Zero),
                    ContentVersion = confirmed.ContentVersionFingerprint,
                    SyncState = SyncItemState.Synced,
                    LocalCachePath = fullLocalPath,
                    LastSyncedAt = DateTimeOffset.UtcNow
                });
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Error("CloudFiles", $"Auto-upload after close failed for {remotePath}: {ex.Message}");
            }
        });
    }

    private void OnNotifyDelete(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out _, out var remotePath)) return;
        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;

        _ = Task.Run(async () =>
        {
            var status = CfApiNative.S_OK;
            var client = _clientResolver(config.SiteId);
            if (client is not null)
            {
                try
                {
                    await client.RemoveAsync(OpenListPath.Parent(remotePath), [OpenListPath.Basename(remotePath)]);
                    ActivityOccurred?.Invoke($"已同步删除云端：{OpenListPath.Basename(remotePath)}");
                }
                catch { status = unchecked((int)0x80070005); }
            }
            var opInfo = new CfApiNative.CF_OPERATION_INFO
            {
                StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
                Type = CfApiNative.CF_OPERATION_TYPE.ACK_DELETE,
                ConnectionKey = connKey,
                TransferKey = txKey,
                RequestKey = reqKey
            };
            var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
            {
                ParamSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_PARAMETERS>(),
                AckCompletionStatus = status
            };
            _ = CfApiNative.CfExecute(in opInfo, ref opParams);
        });
    }

    private void OnNotifyRename(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out _, out var remotePath)) return;
        var targetLocal = parameters.RenameTargetPath != IntPtr.Zero ? Marshal.PtrToStringUni(parameters.RenameTargetPath) ?? "" : "";
        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;

        _ = Task.Run(async () =>
        {
            var status = CfApiNative.S_OK;
            var client = _clientResolver(config.SiteId);
            if (client is not null && !string.IsNullOrEmpty(targetLocal))
            {
                try
                {
                    var newName = Path.GetFileName(targetLocal);
                    await client.RenameAsync(remotePath, newName);
                    ActivityOccurred?.Invoke($"已同步重命名：{OpenListPath.Basename(remotePath)} → {newName}");
                }
                catch { status = unchecked((int)0x80070005); }
            }
            var opInfo = new CfApiNative.CF_OPERATION_INFO
            {
                StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
                Type = CfApiNative.CF_OPERATION_TYPE.ACK_RENAME,
                ConnectionKey = connKey,
                TransferKey = txKey,
                RequestKey = reqKey
            };
            var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
            {
                ParamSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_PARAMETERS>(),
                AckCompletionStatus = status
            };
            _ = CfApiNative.CfExecute(in opInfo, ref opParams);
        });
    }

    private static bool TryResolveContext(in CfApiNative.CF_CALLBACK_INFO info, out CloudSyncRootConfig config, out string fullLocalPath, out string remotePath)
    {
        config = null!;
        fullLocalPath = "";
        remotePath = "/";
        if (info.CallbackContext == IntPtr.Zero) return false;
        var handle = GCHandle.FromIntPtr(info.CallbackContext);
        if (handle.Target is not CloudSyncRootConfig cfg) return false;
        config = cfg;

        var dosVol = info.VolumeDosName != IntPtr.Zero ? Marshal.PtrToStringUni(info.VolumeDosName) ?? "" : "";
        var normRel = info.NormalizedPath != IntPtr.Zero ? Marshal.PtrToStringUni(info.NormalizedPath) ?? "" : "";
        fullLocalPath = dosVol + normRel;

        if (info.FileIdentity != IntPtr.Zero && info.FileIdentityLength > 0)
        {
            var bytes = new byte[info.FileIdentityLength];
            Marshal.Copy(info.FileIdentity, bytes, 0, bytes.Length);
            remotePath = OpenListPath.Normalize(Encoding.UTF8.GetString(bytes));
        }
        else
        {
            var rootFull = Path.GetFullPath(cfg.LocalRootPath).TrimEnd('\\');
            var rel = fullLocalPath.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase)
                ? fullLocalPath[rootFull.Length..].TrimStart('\\').Replace('\\', '/')
                : "";
            remotePath = OpenListPath.Join(cfg.RemoteRootPath, rel);
        }
        return true;
    }

    private static void CompleteTransferDataWithError(long connKey, long txKey, long reqKey, long offset, long length, int hr)
    {
        var opInfo = new CfApiNative.CF_OPERATION_INFO
        {
            StructSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_INFO>(),
            Type = CfApiNative.CF_OPERATION_TYPE.TRANSFER_DATA,
            ConnectionKey = connKey,
            TransferKey = txKey,
            RequestKey = reqKey
        };
        var opParams = new CfApiNative.CF_OPERATION_PARAMETERS
        {
            ParamSize = (uint)Marshal.SizeOf<CfApiNative.CF_OPERATION_PARAMETERS>(),
            CompletionStatus = hr,
            Offset = offset,
            Length = length
        };
        _ = CfApiNative.CfExecute(in opInfo, ref opParams);
    }

    private static SafeFileHandle OpenPlaceholderHandle(string path)
        => File.OpenHandle(path, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite | FileShare.Delete);
}
