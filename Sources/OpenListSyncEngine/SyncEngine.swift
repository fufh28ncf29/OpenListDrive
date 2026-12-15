import Foundation
import OpenListCore
import OpenListSDK

public struct SyncCycleSummary: Sendable {
    public let uploadedCount: Int
    public let downloadedCount: Int
    public let deletedLocalCount: Int
    public let deletedRemoteCount: Int
    public let conflictCount: Int
    public let skippedErrorCount: Int
    public let blockedByMassDeleteGuard: Bool
    public let blockedByAuthExpiry: Bool
    public let completedAt: Date

    public var isFullyClean: Bool {
        skippedErrorCount == 0 && !blockedByMassDeleteGuard && !blockedByAuthExpiry
    }
}

public enum SyncEngineError: Error, LocalizedError, Sendable {
    case overlappingFileProviderDirectory(String)
    case clientNotRegistered(UUID)
    case massDeleteGuardTriggered(count: Int, total: Int)

    public var errorDescription: String? {
        switch self {
        case .overlappingFileProviderDirectory(let path):
            return "禁止对 File Provider 管理的云盘目录 (\(path)) 创建重复的本地目录同步任务"
        case .clientNotRegistered(let id):
            return "站点 (\(id.uuidString)) 尚未连接"
        case .massDeleteGuardTriggered(let count, let total):
            return "触发大规模删除保护：检测到 \(count)/\(total) 个文件待删除，同步已自动暂停等待人工确认"
        }
    }
}

/// Persistent, standalone bidirectional Sync Engine built over OpenListClient & SQLite MetadataDatabase.
/// Coordinates FSEvents local folder sync tasks without ever colliding with File Provider domains.
public actor SyncEngine {
    public let database: MetadataDatabase
    public let container: SharedContainer
    public let cacheManager: CacheManager
    public let changeDetector: RemoteChangeDetector

    private var clients: [UUID: OpenListClient] = [:]
    private var watchers: [UUID: LocalFSEventsWatcher] = [:]
    private var status: SyncEngineStatus = .idle
    private var isPausedByUser: Bool = false
    private var settings: AppSettings = AppSettings()
    private var approvedMassDeleteTaskIDs: Set<UUID> = []
    private var onStatusChanged: (@Sendable (SyncEngineStatus) -> Void)?

    public init(database: MetadataDatabase, container: SharedContainer) {
        self.database = database
        self.container = container
        self.cacheManager = CacheManager(container: container, database: database)
        self.changeDetector = RemoteChangeDetector(database: database)
    }

    public func setStatusCallback(_ callback: (@Sendable (SyncEngineStatus) -> Void)?) {
        self.onStatusChanged = callback
    }

    public func updateSettings(_ newSettings: AppSettings) {
        self.settings = newSettings
    }

    public func registerClient(_ client: OpenListClient, for siteID: UUID) {
        clients[siteID] = client
    }

    public func currentStatus() -> SyncEngineStatus { status }

    public func pause() {
        isPausedByUser = true
        setStatus(.pausedByUser)
    }

    public func resume() {
        isPausedByUser = false
        setStatus(.idle)
    }

    public func approvePendingMassDeletion(for taskID: UUID) {
        approvedMassDeleteTaskIDs.insert(taskID)
        if status == .pausedMassDeleteGuard {
            setStatus(.idle)
        }
    }

    // MARK: - Standalone Folder Sync Task Management

    public func addFolderSyncTask(_ task: FolderSyncTask) async throws {
        let existing = (try? await database.fetchFolderSyncTasks()) ?? []
        let otherPaths = existing.filter { $0.id != task.id }.map(\.localFolderPath)
        let validation = LocalSyncPathValidator.validatePath(task.localFolderPath, existingTaskPaths: otherPaths)
        guard validation.valid else {
            throw SyncEngineError.overlappingFileProviderDirectory(validation.reason ?? task.localFolderPath)
        }
        try await database.saveFolderSyncTask(task)
        if task.enabled {
            startWatcher(for: task)
        }
    }

    public func removeFolderSyncTask(id: UUID) async throws {
        watchers[id]?.stop()
        watchers.removeValue(forKey: id)
        try await database.deleteFolderSyncTask(id: id)
    }

    public func startAllWatchers() async {
        let tasks = (try? await database.fetchFolderSyncTasks()) ?? []
        for task in tasks where task.enabled {
            startWatcher(for: task)
        }
    }

    public func stopAllWatchers() {
        for watcher in watchers.values {
            watcher.stop()
        }
        watchers.removeAll()
    }

    private func startWatcher(for task: FolderSyncTask) {
        watchers[task.id]?.stop()
        let watcher = LocalFSEventsWatcher(path: task.localFolderPath) { [weak self] _ in
            Task {
                _ = try? await self?.runFolderSync(task: task, forceRemoteRefresh: false)
            }
        }
        watcher.start()
        watchers[task.id] = watcher
    }

    // MARK: - Bidirectional Folder Sync Algorithm

    /// Executes one full, deterministic, crash-recoverable sync cycle for a standalone `FolderSyncTask`.
    /// Enforces:
    /// - Ignore rules & selective subpaths
    /// - Network/server errors NEVER trigger local deletions
    /// - Auth expiry pauses sync immediately
    /// - Mass-delete safety guard pauses sync before deleting large batches
    /// - Conflict copy preservation (never silently overwrites local edits)
    /// - Post-upload confirmation before marking `.synced`
    public func runFolderSync(task: FolderSyncTask, forceRemoteRefresh: Bool = true) async throws -> SyncCycleSummary {
        guard !isPausedByUser else {
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 0, blockedByMassDeleteGuard: false,
                blockedByAuthExpiry: false, completedAt: Date()
            )
        }
        let validation = LocalSyncPathValidator.validatePath(task.localFolderPath)
        guard validation.valid else {
            throw SyncEngineError.overlappingFileProviderDirectory(validation.reason ?? task.localFolderPath)
        }
        guard let client = clients[task.siteID] else {
            throw SyncEngineError.clientNotRegistered(task.siteID)
        }

        setStatus(.syncing)
        let localRoot = URL(fileURLWithPath: task.localFolderPath, isDirectory: true)
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)

        // 1. Fetch remote listing (if this fails due to network/auth/5xx, abort WITHOUT deleting any local file!)
        let remoteEntries: [String: RemoteFileItem]
        do {
            remoteEntries = try await collectRemoteTree(
                client: client,
                remoteRoot: task.remoteFolderPath,
                selectiveSubpaths: task.selectiveSubpaths,
                ignorePatterns: task.ignorePatterns,
                refresh: forceRemoteRefresh
            )
        } catch let olErr as OpenListError where olErr.isAuthFailure {
            setStatus(.pausedAuthExpired)
            try? await database.appendAuditLog(
                siteID: task.siteID,
                category: "Sync",
                action: "AuthPaused",
                targetPath: task.remoteFolderPath,
                outcome: "paused",
                detail: olErr.localizedDescription
            )
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 1, blockedByMassDeleteGuard: false,
                blockedByAuthExpiry: true, completedAt: Date()
            )
        } catch {
            // Network/server error -> NEVER delete local files, NEVER report "All Synced"!
            setStatus(error is OpenListError ? .offline : .error)
            try? await database.appendAuditLog(
                siteID: task.siteID,
                category: "Sync",
                action: "RemoteScanFailed",
                targetPath: task.remoteFolderPath,
                outcome: "error",
                detail: "远程目录读取失败，已保护本地文件不被删除: \(error.localizedDescription)"
            )
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 1, blockedByMassDeleteGuard: false,
                blockedByAuthExpiry: false, completedAt: Date()
            )
        }

        // 2. Scan local directory tree
        let localFiles = collectLocalTree(
            localRoot: localRoot,
            selectiveSubpaths: task.selectiveSubpaths,
            ignorePatterns: task.ignorePatterns
        )

        // 3. Load tracked baseline index for this task's remote prefix
        let trackedAll = try await database.fetchAllItems(siteID: task.siteID)
        var baselineByRelPath: [String: IndexedFileRecord] = [:]
        for rec in trackedAll where !rec.isDir {
            if let rel = relativePath(of: rec.remotePath, under: task.remoteFolderPath) {
                baselineByRelPath[rel] = rec
            }
        }

        // 4. Plan actions (and evaluate Mass-Delete Guard BEFORE performing any deletion!)
        let allRelPaths = Set(localFiles.keys).union(remoteEntries.keys).union(baselineByRelPath.keys)
        var pendingLocalDeletes: [(rel: String, localURL: URL, baseline: IndexedFileRecord)] = []
        var pendingRemoteDeletes: [(rel: String, remote: RemoteFileItem, baseline: IndexedFileRecord)] = []

        for rel in allRelPaths {
            let localInfo = localFiles[rel]
            let remoteInfo = remoteEntries[rel]
            let baseline = baselineByRelPath[rel]

            if let localInfo, remoteInfo == nil, let baseline {
                // Previously synced, now missing on remote -> candidate local delete (ONLY in bidirectional or downloadOnly!)
                let localModifiedSinceSync = isLocalModified(localInfo: localInfo, baseline: baseline)
                if !localModifiedSinceSync && (task.direction == .bidirectional || task.direction == .downloadOnly) {
                    pendingLocalDeletes.append((rel, localInfo.url, baseline))
                }
            } else if localInfo == nil, let remoteInfo, !remoteInfo.isDir, let baseline {
                // Previously synced, now deleted locally -> candidate remote delete (NEVER in autoBackup or downloadOnly!)
                let remoteModifiedSinceSync = remoteInfo.contentVersionFingerprint != baseline.contentVersion
                if !remoteModifiedSinceSync && (task.direction == .bidirectional || task.direction == .uploadOnly) {
                    pendingRemoteDeletes.append((rel, remoteInfo, baseline))
                }
            }
        }

        // MASS-DELETE SAFETY GUARD
        let totalPendingDeletes = pendingLocalDeletes.count + pendingRemoteDeletes.count
        let trackedCount = max(1, baselineByRelPath.count)
        let deleteRatio = Double(totalPendingDeletes) / Double(trackedCount)
        let exceedsThreshold = totalPendingDeletes >= settings.massDeleteThresholdCount ||
            (trackedCount >= 10 && deleteRatio >= settings.massDeleteThresholdRatio && totalPendingDeletes >= 5)

        if exceedsThreshold && !approvedMassDeleteTaskIDs.contains(task.id) {
            setStatus(.pausedMassDeleteGuard)
            try? await database.appendAuditLog(
                siteID: task.siteID,
                category: "SyncSafety",
                action: "MassDeleteGuard",
                targetPath: task.remoteFolderPath,
                outcome: "blocked",
                detail: "拦截 \(totalPendingDeletes)/\(trackedCount) 个异常批量删除操作，等待用户人工确认"
            )
            return SyncCycleSummary(
                uploadedCount: 0, downloadedCount: 0, deletedLocalCount: 0, deletedRemoteCount: 0,
                conflictCount: 0, skippedErrorCount: 0, blockedByMassDeleteGuard: true,
                blockedByAuthExpiry: false, completedAt: Date()
            )
        }
        approvedMassDeleteTaskIDs.remove(task.id)

        // 5. Execute planned sync actions cleanly
        var uploaded = 0
        var downloaded = 0
        var deletedLocal = 0
        var deletedRemote = 0
        var conflicts = 0
        var errors = 0

        // Ensure remote directories exist before uploading files
        let fm = FileManager.default
        for rel in allRelPaths.sorted() {
            let localInfo = localFiles[rel]
            let remoteInfo = remoteEntries[rel]
            let baseline = baselineByRelPath[rel]
            let fullRemotePath = OpenListPath.joining(task.remoteFolderPath, rel)
            let localURL = localRoot.appendingPathComponent(rel)

            do {
                switch (localInfo, remoteInfo, baseline) {
                case let (local?, nil, nil):
                    // New local file -> Upload
                    guard task.direction != .downloadOnly else { continue }
                    try await ensureRemoteParentDirs(client: client, remotePath: fullRemotePath, root: task.remoteFolderPath)
                    let confirmed = try await client.uploadFileStream(
                        localFileURL: local.url,
                        remotePath: fullRemotePath,
                        verifyChecksum: settings.verifyChecksumWhenSupported
                    )
                    try await recordSyncedState(siteID: task.siteID, remote: confirmed, localURL: local.url)
                    uploaded += 1

                case let (nil, remote?, nil):
                    // New remote file -> Download (skipped in uploadOnly and autoBackup)
                    guard !remote.isDir, task.direction == .bidirectional || task.direction == .downloadOnly else { continue }
                    let downloadedMeta = try await client.downloadFileStream(
                        remotePath: remote.path,
                        destinationURL: localURL,
                        verifyChecksum: settings.verifyChecksumWhenSupported
                    )
                    try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: localURL)
                    downloaded += 1

                case let (local?, remote?, baseline?):
                    guard !remote.isDir else { continue }
                    let localChanged = isLocalModified(localInfo: local, baseline: baseline)
                    let remoteChanged = remote.contentVersionFingerprint != baseline.contentVersion

                    if localChanged && remoteChanged {
                        // BOTH changed -> Conflict! Preserve local conflict copy, then download remote to original path.
                        let conflictURL = try ConflictResolver.preserveLocalConflictCopy(at: local.url)
                        let conflictRemotePath = OpenListPath.joining(
                            OpenListPath.parent(of: fullRemotePath),
                            conflictURL.lastPathComponent
                        )
                        if task.direction != .downloadOnly {
                            _ = try? await client.uploadFileStream(
                                localFileURL: conflictURL,
                                remotePath: conflictRemotePath,
                                verifyChecksum: settings.verifyChecksumWhenSupported
                            )
                        }
                        let downloadedMeta = try await client.downloadFileStream(
                            remotePath: remote.path,
                            destinationURL: local.url,
                            verifyChecksum: settings.verifyChecksumWhenSupported
                        )
                        try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: local.url)
                        let conflictRec = SyncConflictRecord(
                            siteID: task.siteID,
                            originalPath: fullRemotePath,
                            conflictCopyPath: conflictURL.path,
                            reason: "本地与云端在同步间隔内同时被修改，已保留本地冲突副本"
                        )
                        try await database.saveConflict(conflictRec)
                        conflicts += 1
                    } else if localChanged && task.direction != .downloadOnly {
                        let confirmed = try await client.uploadFileStream(
                            localFileURL: local.url,
                            remotePath: fullRemotePath,
                            verifyChecksum: settings.verifyChecksumWhenSupported
                        )
                        try await recordSyncedState(siteID: task.siteID, remote: confirmed, localURL: local.url)
                        uploaded += 1
                    } else if remoteChanged && task.direction != .uploadOnly {
                        let downloadedMeta = try await client.downloadFileStream(
                            remotePath: remote.path,
                            destinationURL: local.url,
                            verifyChecksum: settings.verifyChecksumWhenSupported
                        )
                        try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: local.url)
                        downloaded += 1
                    }

                case let (local?, remote?, nil):
                    // Both exist with no baseline (initial sync join)
                    guard !remote.isDir else { continue }
                    if local.size == remote.size {
                        // Same size: if driver provides hash, verify equality before assuming synced
                        if let rHash = remote.preferredHash {
                            let same = (try? ChecksumVerifier.verify(
                                fileURL: local.url,
                                algorithm: rHash.algorithm,
                                expectedHex: rHash.value
                            )) ?? false
                            if same {
                                try await recordSyncedState(siteID: task.siteID, remote: remote, localURL: local.url)
                                continue
                            }
                        } else {
                            try await recordSyncedState(siteID: task.siteID, remote: remote, localURL: local.url)
                            continue
                        }
                    }
                    // Differing contents without baseline -> preserve local conflict copy safely!
                    let conflictURL = try ConflictResolver.preserveLocalConflictCopy(at: local.url)
                    let downloadedMeta = try await client.downloadFileStream(
                        remotePath: remote.path,
                        destinationURL: local.url,
                        verifyChecksum: settings.verifyChecksumWhenSupported
                    )
                    try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: local.url)
                    try await database.saveConflict(SyncConflictRecord(
                        siteID: task.siteID,
                        originalPath: fullRemotePath,
                        conflictCopyPath: conflictURL.path,
                        reason: "首次关联同步时本地与云端同名文件内容不一致，已保留本地冲突副本"
                    ))
                    conflicts += 1

                case let (local?, nil, baseline?):
                    // Remote deleted, local still present
                    if isLocalModified(localInfo: local, baseline: baseline) || task.direction == .autoBackup {
                        // Protect user's local edits (or autoBackup policy): re-upload instead of deleting!
                        if task.direction != .downloadOnly {
                            try await ensureRemoteParentDirs(client: client, remotePath: fullRemotePath, root: task.remoteFolderPath)
                            let confirmed = try await client.uploadFileStream(
                                localFileURL: local.url,
                                remotePath: fullRemotePath,
                                verifyChecksum: settings.verifyChecksumWhenSupported
                            )
                            try await recordSyncedState(siteID: task.siteID, remote: confirmed, localURL: local.url)
                            uploaded += 1
                        }
                    } else if task.direction == .bidirectional || task.direction == .downloadOnly {
                        try fm.removeItem(at: local.url)
                        try await database.deleteItem(id: baseline.id)
                        deletedLocal += 1
                    }

                case let (nil, remote?, baseline?):
                    // Local deleted, remote still present
                    guard !remote.isDir else { continue }
                    if task.direction == .autoBackup {
                        // Auto-backup NEVER deletes remote files when local is deleted!
                        continue
                    }
                    let remoteChanged = remote.contentVersionFingerprint != baseline.contentVersion
                    if remoteChanged {
                        if task.direction == .bidirectional || task.direction == .downloadOnly {
                            let downloadedMeta = try await client.downloadFileStream(
                                remotePath: remote.path,
                                destinationURL: localURL,
                                verifyChecksum: settings.verifyChecksumWhenSupported
                            )
                            try await recordSyncedState(siteID: task.siteID, remote: downloadedMeta, localURL: localURL)
                            downloaded += 1
                        }
                    } else if task.direction == .bidirectional || task.direction == .uploadOnly {
                        try await client.remove(
                            dir: OpenListPath.parent(of: remote.path),
                            names: [OpenListPath.basename(of: remote.path)]
                        )
                        try await database.deleteItem(id: baseline.id)
                        deletedRemote += 1
                    }

                case let (nil, nil, baseline?):
                    try await database.deleteItem(id: baseline.id)

                case (nil, nil, nil):
                    break
                }
            } catch let olErr as OpenListError where olErr.isAuthFailure {
                setStatus(.pausedAuthExpired)
                return SyncCycleSummary(
                    uploadedCount: uploaded, downloadedCount: downloaded, deletedLocalCount: deletedLocal,
                    deletedRemoteCount: deletedRemote, conflictCount: conflicts, skippedErrorCount: errors + 1,
                    blockedByMassDeleteGuard: false, blockedByAuthExpiry: true, completedAt: Date()
                )
            } catch {
                errors += 1
                DiagnosticLogger.shared.error("SyncEngine", "Failed syncing \(rel): \(error.localizedDescription)")
            }
        }

        // Update task metadata
        var updatedTask = task
        updatedTask.lastSyncAt = Date()
        updatedTask.lastStatus = errors == 0
            ? "已同步（↑\(uploaded) ↓\(downloaded) 冲突\(conflicts)）"
            : "部分失败（\(errors) 个错误）"
        try? await database.saveFolderSyncTask(updatedTask)

        // NEVER report `.idle` ("All Synced") if any error occurred or unuploaded items remain!
        let remainingUnuploaded = (try? await database.fetchItemsWithUnuploadedChanges(siteID: task.siteID)) ?? []
        if errors > 0 || !remainingUnuploaded.isEmpty {
            setStatus(.error)
        } else {
            setStatus(.idle)
        }

        return SyncCycleSummary(
            uploadedCount: uploaded,
            downloadedCount: downloaded,
            deletedLocalCount: deletedLocal,
            deletedRemoteCount: deletedRemote,
            conflictCount: conflicts,
            skippedErrorCount: errors,
            blockedByMassDeleteGuard: false,
            blockedByAuthExpiry: false,
            completedAt: Date()
        )
    }

    // MARK: - Helpers

    private struct LocalFileEntry {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private func collectLocalTree(
        localRoot: URL,
        selectiveSubpaths: [String],
        ignorePatterns: [String]
    ) -> [String: LocalFileEntry] {
        var result: [String: LocalFileEntry] = [:]
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: localRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: []
        ) else {
            return result
        }
        let rootPath = localRoot.standardizedFileURL.path
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let full = fileURL.standardizedFileURL.path
            guard full.hasPrefix(rootPath) else { continue }
            var rel = String(full.dropFirst(rootPath.count))
            if rel.hasPrefix("/") { rel.removeFirst() }
            if rel.isEmpty { continue }
            if IgnoreRuleMatcher.shouldIgnore(path: rel, patterns: ignorePatterns) { continue }
            if !matchesSelectiveSubpaths(rel, selectiveSubpaths: selectiveSubpaths) { continue }
            result[rel] = LocalFileEntry(
                url: fileURL,
                size: Int64(vals.fileSize ?? 0),
                modified: vals.contentModificationDate ?? Date()
            )
        }
        return result
    }

    private func collectRemoteTree(
        client: OpenListClient,
        remoteRoot: String,
        selectiveSubpaths: [String],
        ignorePatterns: [String],
        refresh: Bool
    ) async throws -> [String: RemoteFileItem] {
        var result: [String: RemoteFileItem] = [:]
        var queue: [String] = [OpenListPath.normalize(remoteRoot)]

        while !queue.isEmpty {
            let dir = queue.removeFirst()
            let listing = try await client.listAllEntries(path: dir, refresh: refresh)
            for item in listing.items {
                guard let rel = relativePath(of: item.path, under: remoteRoot) else { continue }
                if IgnoreRuleMatcher.shouldIgnore(path: rel, patterns: ignorePatterns) { continue }
                if item.isDir {
                    queue.append(item.path)
                } else {
                    if !matchesSelectiveSubpaths(rel, selectiveSubpaths: selectiveSubpaths) { continue }
                    result[rel] = item
                }
            }
        }
        return result
    }

    private func ensureRemoteParentDirs(client: OpenListClient, remotePath: String, root: String) async throws {
        let parent = OpenListPath.parent(of: remotePath)
        let normRoot = OpenListPath.normalize(root)
        guard parent != normRoot && parent.hasPrefix(normRoot) else { return }
        let suffix = String(parent.dropFirst(normRoot.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var current = normRoot
        for part in suffix.split(separator: "/") {
            current = OpenListPath.joining(current, String(part))
            do {
                try await client.mkdir(path: current)
            } catch OpenListError.alreadyExists {
                continue
            } catch {
                // Ignore if already exists on drivers that return generic 500 for existing dir
                if (try? await client.getItem(path: current)) != nil {
                    continue
                }
                throw error
            }
        }
    }

    private func recordSyncedState(siteID: UUID, remote: RemoteFileItem, localURL: URL) async throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let localMod = (attrs?[.modificationDate] as? Date) ?? Date()
        let existing = try await database.fetchItem(siteID: siteID, remotePath: remote.path)
        let gen = try await database.nextGeneration(for: siteID)
        let record = IndexedFileRecord(
            id: existing?.id ?? UUID().uuidString,
            siteID: siteID,
            remotePath: remote.path,
            parentID: existing?.parentID ?? "folder_sync",
            name: remote.name,
            isDir: remote.isDir,
            size: remote.size,
            remoteModified: remote.modified,
            localModified: localMod,
            contentVersion: remote.contentVersionFingerprint,
            metadataVersion: "\(gen)",
            hashAlgorithm: remote.preferredHash?.algorithm,
            hashValue: remote.preferredHash?.value,
            provider: remote.provider,
            canWrite: remote.canWrite,
            syncState: .synced,
            isPinnedOffline: true,
            localCachePath: localURL.path,
            lastSyncedAt: Date(),
            lastError: nil,
            generation: gen
        )
        try await database.upsertItem(record)
    }

    private func isLocalModified(localInfo: LocalFileEntry, baseline: IndexedFileRecord) -> Bool {
        if localInfo.size != baseline.size { return true }
        guard let baseMod = baseline.localModified else { return true }
        return abs(localInfo.modified.timeIntervalSince(baseMod)) > 1.5
    }

    private func relativePath(of fullPath: String, under root: String) -> String? {
        let normFull = OpenListPath.normalize(fullPath)
        let normRoot = OpenListPath.normalize(root)
        if normRoot == "/" {
            let trimmed = String(normFull.dropFirst())
            return trimmed.isEmpty ? nil : trimmed
        }
        guard normFull.hasPrefix(normRoot + "/") else { return nil }
        return String(normFull.dropFirst(normRoot.count + 1))
    }

    private func matchesSelectiveSubpaths(_ relPath: String, selectiveSubpaths: [String]) -> Bool {
        if selectiveSubpaths.isEmpty { return true }
        for allowed in selectiveSubpaths {
            let clean = allowed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if clean.isEmpty { return true }
            if relPath == clean || relPath.hasPrefix(clean + "/") {
                return true
            }
        }
        return false
    }

    private func setStatus(_ newStatus: SyncEngineStatus) {
        status = newStatus
        onStatusChanged?(newStatus)
    }
}
