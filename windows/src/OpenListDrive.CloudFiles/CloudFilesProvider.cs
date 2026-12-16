using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using OpenListDrive.Core.Logging;
using OpenListDrive.Core.Models;
using OpenListDrive.Core.Paths;
using OpenListDrive.Core.Rules;
using OpenListDrive.Core.Storage;
using OpenListDrive.SDK;

namespace OpenListDrive.CloudFiles;

/// <summary>
/// Live Windows Cloud Files API (CFAPI) Sync Provider handling real Explorer callbacks:
/// - `FETCH_PLACEHOLDERS`: Directly transfers placeholder array via `CfExecute(TRANSFER_PLACEHOLDERS)` with
///   `DISABLE_ON_DEMAND_POPULATION` and exact `ParamSize = 40` (zero `cldflt.sys` re-entrancy deadlock or 0x80070781!)
/// - `FETCH_DATA`: On-demand streaming hydration from OpenList with live Explorer progress (`CfReportProviderProgress`)
/// - `NOTIFY_FILE_CLOSE_COMPLETION` + `FileSystemWatcher`: Auto-uploads BOTH edits to existing placeholders AND
///   brand-new files/folders copied/dragged into the sync root, then marks them `IN_SYNC`!
/// - `NOTIFY_DELETE` / `NOTIFY_RENAME`: Propagates Explorer file operations cleanly with exact `ParamSize = 16`.
/// </summary>
public sealed class CloudFilesProvider : IDisposable
{
    private readonly MetadataDatabase _db;
    private readonly Func<Guid, OpenListClient?> _clientResolver;
    private readonly ConcurrentDictionary<Guid, ActiveConnection> _connections = new();
    private readonly ConcurrentDictionary<string, byte> _inFlightUploads = new(StringComparer.OrdinalIgnoreCase);

    // Keep delegates pinned for the lifetime of the provider so GC never collects native callback thunks!
    private readonly CfApiNative.CF_CALLBACK _fetchDataDelegate;
    private readonly CfApiNative.CF_CALLBACK _fetchPlaceholdersDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyCloseDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyDeleteDelegate;
    private readonly CfApiNative.CF_CALLBACK _notifyRenameDelegate;

    public event Action<string>? ActivityOccurred;
    public event Action<CloudActivityEvent>? ActivityRecorded;

    /// <summary>
    /// Hooks wired by AppCoordinator to route ALL CFAPI uploads & on-demand hydrations into the unified TransferEngine Task Center!
    /// </summary>
    public Func<string, Guid, string, TransferOrigin, string?, Func<RemoteFileItem?, Task>?, Task>? EnqueueUploadTaskAsync { get; set; }
    public Func<TransferKind, TransferOrigin, string?, string, Guid?, string, Guid?, string, long, Guid>? BeginTrackedTransfer { get; set; }
    public Action<Guid, long, long, double>? UpdateTrackedTransfer { get; set; }
    public Func<Guid, bool, string?, Task>? CompleteTrackedTransferAsync { get; set; }

    private sealed class ActiveConnection
    {
        public required CloudSyncRootConfig Config { get; init; }
        public required long ConnectionKey { get; init; }
        public required GCHandle ContextHandle { get; init; }
        public FileSystemWatcher? Watcher { get; init; }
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
            CfApiNative.CF_CONNECT_FLAGS.REQUIRE_PROCESS_INFO
                | CfApiNative.CF_CONNECT_FLAGS.REQUIRE_FULL_FILE_PATH
                | CfApiNative.CF_CONNECT_FLAGS.BLOCK_SELF_IMPLICIT_HYDRATION,
            out var key);

        if (hr != CfApiNative.S_OK)
        {
            handle.Free();
            Marshal.ThrowExceptionForHR(hr);
        }

        // Watch for brand-new normal files/folders copied or dragged into the CFAPI root by the user!
        FileSystemWatcher? watcher = null;
        try
        {
            watcher = new FileSystemWatcher(config.LocalRootPath)
            {
                IncludeSubdirectories = true,
                NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size,
                InternalBufferSize = 64 * 1024,
                EnableRaisingEvents = true
            };
            watcher.Created += (_, e) => ScheduleNewLocalItemUpload(config, e.FullPath);
            watcher.Changed += (_, e) => ScheduleNewLocalItemUpload(config, e.FullPath);
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Warn("CloudFiles", $"Watcher init skipped for {config.LocalRootPath}: {ex.Message}");
        }

        _connections[config.Id] = new ActiveConnection
        {
            Config = config,
            ConnectionKey = key,
            ContextHandle = handle,
            Watcher = watcher
        };
        DiagnosticLogger.Shared.Info("CloudFiles", $"Connected CFAPI provider for '{config.DisplayName}' at '{config.LocalRootPath}' (key={key})");
    }

    public void DisconnectSyncRoot(Guid syncRootId)
    {
        if (_connections.TryRemove(syncRootId, out var conn))
        {
            try { conn.Watcher?.Dispose(); } catch { }
            try { _ = CfApiNative.CfDisconnectSyncRoot(conn.ConnectionKey); } catch { }
            if (conn.ContextHandle.IsAllocated) conn.ContextHandle.Free();
        }
    }

    public void Dispose()
    {
        foreach (var id in _connections.Keys.ToList())
            DisconnectSyncRoot(id);
    }

    public static void PinAndHydrateFile(string localFilePath)
    {
        if (!OperatingSystem.IsWindows() || !File.Exists(localFilePath)) return;
        using var handle = OpenPlaceholderHandle(localFilePath);
        _ = CfApiNative.CfSetPinState(handle.DangerousGetHandle(), CfApiNative.CF_PIN_STATE.PINNED, CfApiNative.CF_SET_PIN_FLAGS.NONE, IntPtr.Zero);
        var hr = CfApiNative.CfHydratePlaceholder(handle.DangerousGetHandle(), 0, -1, 0, IntPtr.Zero);
        if (hr != CfApiNative.S_OK) Marshal.ThrowExceptionForHR(hr);
    }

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

    // MARK: - CFAPI Native Callback Implementations

    /// <summary>
    /// Handles Windows Explorer's on-demand directory enumeration callback (`FETCH_PLACEHOLDERS`).
    /// Builds the placeholder array in memory and completes it directly through `CfExecute(TRANSFER_PLACEHOLDERS)`
    /// with `DISABLE_ON_DEMAND_POPULATION` and exact `ParamSize = 40` (prevents Explorer hang & 0x80070781!).
    /// </summary>
    private void OnFetchPlaceholders(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var remotePath))
            return;

        var connKey = info.ConnectionKey;
        var txKey = info.TransferKey;
        var reqKey = info.RequestKey;

        _ = Task.Run(async () =>
        {
            DiagnosticLogger.Shared.Info("CloudFiles", $"FETCH_PLACEHOLDERS '{remotePath}' -> '{fullLocalPath}'");
            IReadOnlyList<RemoteFileItem> items = [];
            var client = _clientResolver(config.SiteId);
            if (client is not null)
            {
                try
                {
                    var cached = await _db.FetchCachedDirectoryListingAsync(config.SiteId, remotePath);
                    if (cached is not null)
                    {
                        items = cached.Value.Listing.Items;
                        // Background refresh if older than 120s
                        if ((DateTimeOffset.UtcNow - cached.Value.IndexedAt).TotalSeconds > 120)
                        {
                            _ = Task.Run(async () =>
                            {
                                try
                                {
                                    var fresh = await client.ListAllEntriesAsync(remotePath);
                                    await _db.SaveDirectoryListingAsync(config.SiteId, remotePath, fresh);
                                }
                                catch { }
                            });
                        }
                    }
                    else
                    {
                        var listing = await client.ListAllEntriesAsync(remotePath);
                        items = listing.Items;
                        await _db.SaveDirectoryListingAsync(config.SiteId, remotePath, listing);
                    }
                }
                catch (Exception ex)
                {
                    DiagnosticLogger.Shared.Warn("CloudFiles", $"FETCH_PLACEHOLDERS list failed for '{remotePath}': {ex.Message}");
                }
            }

            TransferPlaceholdersViaCfExecute(connKey, txKey, reqKey, items);
        });
    }

    private static void TransferPlaceholdersViaCfExecute(long connKey, long txKey, long reqKey, IReadOnlyList<RemoteFileItem> items)
    {
        var structSize = Marshal.SizeOf<CfApiNative.CF_PLACEHOLDER_CREATE_INFO>();
        var allocs = new List<IntPtr>(items.Count * 2 + 1);
        var arrayPtr = IntPtr.Zero;

        try
        {
            if (items.Count > 0)
            {
                arrayPtr = Marshal.AllocHGlobal(structSize * items.Count);
                allocs.Add(arrayPtr);

                var seenNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                var validCount = 0;

                for (var i = 0; i < items.Count; i++)
                {
                    var item = items[i];
                    var safeName = WindowsNtfsPathGuard.SanitizeForNtfs(item.Name);
                    if (!seenNames.Add(safeName)) continue;

                    var namePtr = Marshal.StringToHGlobalUni(safeName);
                    var idBytes = Encoding.UTF8.GetBytes(item.Path);
                    var idPtr = Marshal.AllocHGlobal(idBytes.Length);
                    Marshal.Copy(idBytes, 0, idPtr, idBytes.Length);
                    allocs.Add(namePtr);
                    allocs.Add(idPtr);

                    var mtime = (item.Modified ?? DateTimeOffset.UtcNow).ToFileTime();
                    var ctime = (item.Created ?? item.Modified ?? DateTimeOffset.UtcNow).ToFileTime();
                    var entry = new CfApiNative.CF_PLACEHOLDER_CREATE_INFO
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
                    Marshal.StructureToPtr(entry, IntPtr.Add(arrayPtr, validCount * structSize), false);
                    validCount++;
                }

                ExecuteTransferPlaceholders(connKey, txKey, reqKey, arrayPtr, (uint)validCount);
            }
            else
            {
                ExecuteTransferPlaceholders(connKey, txKey, reqKey, IntPtr.Zero, 0);
            }
        }
        finally
        {
            foreach (var ptr in allocs) Marshal.FreeHGlobal(ptr);
        }
    }

    private static void ExecuteTransferPlaceholders(long connKey, long txKey, long reqKey, IntPtr arrayPtr, uint count)
    {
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
            ParamSize = CfApiNative.TransferPlaceholdersParamSize,
            TransferPlaceholdersFlags = CfApiNative.CF_OPERATION_TRANSFER_PLACEHOLDERS_FLAGS.DISABLE_ON_DEMAND_POPULATION,
            PlaceholdersCompletionStatus = CfApiNative.S_OK,
            PlaceholderTotalCount = count,
            PlaceholderArray = arrayPtr,
            PlaceholderCount = count,
            EntriesProcessed = 0
        };
        var hr = CfApiNative.CfExecute(in opInfo, ref opParams);
        if (hr != CfApiNative.S_OK)
        {
            DiagnosticLogger.Shared.Error("CloudFiles", $"CfExecute(TRANSFER_PLACEHOLDERS, count={count}) failed HR=0x{hr:X8}");
        }
        else
        {
            DiagnosticLogger.Shared.Info("CloudFiles", $"CfExecute(TRANSFER_PLACEHOLDERS) succeeded: {opParams.EntriesProcessed}/{count} entries");
        }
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
                CompleteTransferDataWithError(connKey, txKey, reqKey, reqOffset, reqLength, unchecked((int)0x800704CF));
                return;
            }

            Guid trackedTaskId = Guid.Empty;
            try
            {
                var fileName = OpenListPath.Basename(remotePath);
                ActivityOccurred?.Invoke($"按需水合下载：{fileName}");
                ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "按需下载", remotePath));
                var item = await client.GetItemAsync(remotePath);
                if (BeginTrackedTransfer is not null)
                {
                    trackedTaskId = BeginTrackedTransfer(
                        TransferKind.Download,
                        TransferOrigin.CloudFilesApi,
                        $"CFAPI · {config.DisplayName}",
                        fileName,
                        config.SiteId,
                        remotePath,
                        null,
                        config.LocalRootPath,
                        reqLength);
                }

                const int chunkSize = 256 * 1024; // 4096-byte aligned!
                var buffer = new byte[chunkSize];
                long transferred = 0;
                var startAt = DateTimeOffset.UtcNow;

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
                            ParamSize = CfApiNative.TransferDataParamSize,
                            CompletionStatus = CfApiNative.S_OK,
                            Buffer = nativeBuf,
                            Offset = reqOffset + transferred,
                            Length = read
                        };
                        var hr = CfApiNative.CfExecute(in opInfo, ref opParams);
                        if (hr != CfApiNative.S_OK)
                        {
                            DiagnosticLogger.Shared.Error("CloudFiles", $"CfExecute(TRANSFER_DATA) HR=0x{hr:X8} for '{remotePath}'");
                            if (trackedTaskId != Guid.Empty && CompleteTrackedTransferAsync is not null)
                                await CompleteTrackedTransferAsync(trackedTaskId, false, $"下载中断 (0x{hr:X8})");
                            return;
                        }
                    }
                    finally { Marshal.FreeHGlobal(nativeBuf); }

                    transferred += read;
                    var elapsed = Math.Max(0.05, (DateTimeOffset.UtcNow - startAt).TotalSeconds);
                    if (trackedTaskId != Guid.Empty)
                        UpdateTrackedTransfer?.Invoke(trackedTaskId, transferred, reqLength, transferred / elapsed);
                    _ = CfApiNative.CfReportProviderProgress(connKey, txKey, reqLength, transferred);
                }

                if (trackedTaskId != Guid.Empty && CompleteTrackedTransferAsync is not null)
                    await CompleteTrackedTransferAsync(trackedTaskId, true, null);
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Error("CloudFiles", $"FETCH_DATA failed for {remotePath}: {ex.Message}");
                if (trackedTaskId != Guid.Empty && CompleteTrackedTransferAsync is not null)
                    await CompleteTrackedTransferAsync(trackedTaskId, false, ex.Message);
                CompleteTransferDataWithError(connKey, txKey, reqKey, reqOffset, reqLength, unchecked((int)0x80070005));
            }
        });
    }

    private void OnFileCloseCompletion(in CfApiNative.CF_CALLBACK_INFO info, in CfApiNative.CF_CALLBACK_PARAMETERS parameters)
    {
        if (!TryResolveContext(info, out var config, out var fullLocalPath, out var remotePath)) return;
        if (!File.Exists(fullLocalPath)) return;

        _ = Task.Run(() => UploadLocalFileAndMarkInSyncAsync(config, fullLocalPath, remotePath));
    }

    /// <summary>
    /// Detects brand-new normal files/folders dragged or copied into the CFAPI folder in Explorer,
    /// waits until the write finishes, uploads to OpenList, and converts to an IN_SYNC placeholder!
    /// </summary>
    private void ScheduleNewLocalItemUpload(CloudSyncRootConfig config, string fullLocalPath)
    {
        if (!_inFlightUploads.TryAdd(fullLocalPath, 0)) return;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(700); // Debounce Explorer copy burst
                var rootFull = Path.GetFullPath(config.LocalRootPath).TrimEnd('\\');
                if (!fullLocalPath.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase)) return;
                var rel = fullLocalPath[rootFull.Length..].TrimStart('\\').Replace('\\', '/');
                if (string.IsNullOrEmpty(rel) || IgnoreRuleMatcher.ShouldIgnore(rel, IgnoreRuleMatcher.DefaultPatterns))
                    return;

                var remotePath = OpenListPath.Join(config.RemoteRootPath, rel);

                if (Directory.Exists(fullLocalPath))
                {
                    var attr = (uint)File.GetAttributes(fullLocalPath);
                    var state = CfApiNative.CfGetPlaceholderStateFromAttributeTag(attr, 0);
                    if ((state & CfApiNative.CF_PLACEHOLDER_STATE.PLACEHOLDER) != 0) return;

                    var client = _clientResolver(config.SiteId);
                    if (client is null) return;
                    try
                    {
                        await client.MkdirAsync(remotePath);
                        ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "新建云端目录", remotePath));
                    }
                    catch { }

                    // Also enqueue any files already copied inside the dragged folder!
                    try
                    {
                        foreach (var childFile in Directory.EnumerateFiles(fullLocalPath, "*", SearchOption.AllDirectories))
                            ScheduleNewLocalItemUpload(config, childFile);
                    }
                    catch { }
                    return;
                }

                if (!File.Exists(fullLocalPath)) return;
                var fileAttr = (uint)File.GetAttributes(fullLocalPath);
                // Ignore pure cloud-only unhydrated placeholders (RecallOnDataAccess = 0x00400000)
                if ((fileAttr & 0x00400000) != 0) return;

                // Wait until Windows Explorer finishes copying all bytes (checks BOTH unlock AND file-size stability!)
                long lastLen = -1;
                for (var attempt = 0; attempt < 30; attempt++)
                {
                    if (!File.Exists(fullLocalPath)) return;
                    try
                    {
                        var len = new FileInfo(fullLocalPath).Length;
                        await using (var probe = new FileStream(fullLocalPath, FileMode.Open, FileAccess.Read, FileShare.Read)) { }
                        if (len == lastLen) break;
                        lastLen = len;
                    }
                    catch (IOException) { }
                    await Task.Delay(500);
                }

                await UploadLocalFileAndMarkInSyncAsync(config, fullLocalPath, remotePath);
            }
            catch (Exception ex)
            {
                DiagnosticLogger.Shared.Warn("CloudFiles", $"New item upload skipped for '{fullLocalPath}': {ex.Message}");
            }
            finally
            {
                _inFlightUploads.TryRemove(fullLocalPath, out _);
            }
        });
    }

    private async Task UploadLocalFileAndMarkInSyncAsync(CloudSyncRootConfig config, string fullLocalPath, string remotePath)
    {
        var client = _clientResolver(config.SiteId);
        if (client is null || !File.Exists(fullLocalPath)) return;
        try
        {
            var fi = new FileInfo(fullLocalPath);
            var existing = await _db.FetchItemAsync(config.SiteId, remotePath);
            if (existing is not null && existing.Size == fi.Length && existing.LocalModified.HasValue
                && Math.Abs((fi.LastWriteTimeUtc - existing.LocalModified.Value.UtcDateTime).TotalSeconds) < 1.5)
                return;

            DiagnosticLogger.Shared.Info("CloudFiles", $"Enqueuing CFAPI upload '{fullLocalPath}' -> '{remotePath}' ({fi.Length} bytes)");
            ActivityOccurred?.Invoke($"已加入上传任务：{fi.Name}");
            ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "加入上传队列", $"{fi.Name} → {remotePath}"));

            async Task OnUploadConfirmedAsync(RemoteFileItem? confirmed)
            {
                if (confirmed is null) return;
                try
                {
                    using var h = OpenPlaceholderHandle(fullLocalPath);
                    var idBytes = Encoding.UTF8.GetBytes(confirmed.Path);
                    var idPtr = Marshal.AllocHGlobal(idBytes.Length);
                    try
                    {
                        Marshal.Copy(idBytes, 0, idPtr, idBytes.Length);
                        _ = CfApiNative.CfConvertToPlaceholder(h.DangerousGetHandle(), idPtr, (uint)idBytes.Length, CfApiNative.CF_CONVERT_FLAGS.MARK_IN_SYNC, out _, IntPtr.Zero);
                    }
                    finally { Marshal.FreeHGlobal(idPtr); }
                    _ = CfApiNative.CfSetInSyncState(h.DangerousGetHandle(), CfApiNative.CF_IN_SYNC_STATE.IN_SYNC, CfApiNative.CF_SET_IN_SYNC_FLAGS.NONE, IntPtr.Zero);
                }
                catch { }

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
                ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "上传并同步完成", confirmed.Path));
                DiagnosticLogger.Shared.Info("CloudFiles", $"Upload & IN_SYNC complete: '{confirmed.Path}'");
            }

            if (EnqueueUploadTaskAsync is not null)
            {
                // Route through unified TransferEngine so user sees live progress %, MB/s speed, ETA, Pause/Retry!
                await EnqueueUploadTaskAsync(
                    fullLocalPath,
                    config.SiteId,
                    remotePath,
                    TransferOrigin.CloudFilesApi,
                    $"CFAPI · {config.DisplayName}",
                    OnUploadConfirmedAsync);
            }
            else
            {
                var confirmed = await client.UploadFileStreamAsync(fullLocalPath, remotePath);
                await OnUploadConfirmedAsync(confirmed);
            }
        }
        catch (Exception ex)
        {
            DiagnosticLogger.Shared.Error("CloudFiles", $"Upload enqueue failed for {remotePath}: {ex.Message}");
        }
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
                    ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "删除云端项目", remotePath));
                }
                catch (Exception ex)
                {
                    DiagnosticLogger.Shared.Warn("CloudFiles", $"NOTIFY_DELETE failed for '{remotePath}': {ex.Message}");
                    status = unchecked((int)0x80070005);
                }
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
                ParamSize = CfApiNative.AckDeleteParamSize,
                AckCompletionStatus = status
            };
            var hr = CfApiNative.CfExecute(in opInfo, ref opParams);
            if (hr != CfApiNative.S_OK)
                DiagnosticLogger.Shared.Error("CloudFiles", $"CfExecute(ACK_DELETE) HR=0x{hr:X8}");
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
                    ActivityRecorded?.Invoke(new CloudActivityEvent(DateTimeOffset.Now, TransferOrigin.CloudFilesApi, "重命名云端项目", $"{OpenListPath.Basename(remotePath)} → {newName}"));
                }
                catch (Exception ex)
                {
                    DiagnosticLogger.Shared.Warn("CloudFiles", $"NOTIFY_RENAME failed for '{remotePath}': {ex.Message}");
                    status = unchecked((int)0x80070005);
                }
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
                ParamSize = CfApiNative.AckRenameParamSize,
                AckCompletionStatus = status
            };
            var hr = CfApiNative.CfExecute(in opInfo, ref opParams);
            if (hr != CfApiNative.S_OK)
                DiagnosticLogger.Shared.Error("CloudFiles", $"CfExecute(ACK_RENAME) HR=0x{hr:X8}");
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
            ParamSize = CfApiNative.TransferDataParamSize,
            CompletionStatus = hr,
            Offset = offset,
            Length = length
        };
        _ = CfApiNative.CfExecute(in opInfo, ref opParams);
    }

    private static SafeFileHandle OpenPlaceholderHandle(string path)
        => File.OpenHandle(path, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite | FileShare.Delete);
}
