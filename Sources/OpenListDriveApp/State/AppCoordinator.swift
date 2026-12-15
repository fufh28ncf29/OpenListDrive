import AppKit
import Foundation
import Observation
import OpenListCore
import OpenListSDK
import OpenListService
import OpenListSyncEngine
import OpenListUpdate
import SwiftUI

public enum SidebarSection: Hashable, Identifiable {
    case files
    case favorites
    case recents
    case transfers
    case syncAndConflicts
    case nativeAdmin
    case localService

    public var id: Self { self }
}

/// Central @MainActor coordinator wiring all OpenList Drive engines, local OpenList service,
/// multi-server OpenList + standalone WebDAV clients, native Finder WebDAV mount, and macOS UI.
/// 100% free of Apple Developer-signing-only dependencies (no FileProvider.appex / no App Groups).
@MainActor
@Observable
public final class AppCoordinator {
    public let container: SharedContainer
    public let configStore: ConfigurationStore
    public let credentialStore: CredentialStoreProtocol
    public let database: MetadataDatabase?
    public let processManager: OpenListProcessManager
    public let kernelUpdateManager: KernelUpdateManager
    public let appUpdateManager: AppUpdateManager
    public let syncEngine: SyncEngine?
    public let transferEngine: TransferEngine?

    // Published UI state
    public var settings: AppSettings = AppSettings()
    public var sites: [SiteProfile] = []
    public var selectedSiteID: UUID?
    public var selectedSection: SidebarSection = .files

    // Local OpenList service state
    public var localServiceState: LocalServiceState = .stopped
    public var localServiceLogs: [String] = []
    public var installedKernelVersion: String = "检测中..."
    public var databaseBackups: [DatabaseBackupInfo] = []

    // File browser state + Navigation History + Search
    public var currentPath: String = "/"
    public var backStack: [String] = []
    public var forwardStack: [String] = []
    public var directoryItems: [RemoteFileItem] = []
    public var currentProvider: String = ""
    public var currentDirectoryCanWrite: Bool = false
    public var storagesBySite: [UUID: [StorageMountInfo]] = [:]
    public var userInfoBySite: [UUID: UserAccountInfo] = [:]
    public var favorites: Set<String> = []
    public var recentItems: [(path: String, name: String, isDir: Bool, accessedAt: Date)] = []
    public var isLoadingDirectory: Bool = false
    public var searchQuery: String = ""
    public var searchScopeGlobal: Bool = false
    public var isSearching: Bool = false
    public var selectedItemPaths: Set<String> = []
    public var inspectedItem: RemoteFileItem?

    // Sync & Transfer state
    public var syncStatus: SyncEngineStatus = .idle
    public var folderSyncTasks: [FolderSyncTask] = []
    public var conflicts: [SyncConflictRecord] = []
    public var transfers: [TransferTaskRecord] = []
    public var uploadSpeedBps: Double = 0
    public var downloadSpeedBps: Double = 0
    public var cacheUsageBytes: Int64 = 0

    // Native Finder WebDAV Mounts (Zero Developer-Signing Required!)
    public var mountedWebDAVVolumes: [MountedWebDAVVolume] = []
    public var lanIPAddress: String? = WebDAVMountManager.localLANIPAddress()

    // Diagnostics & Updates
    public var auditLogs: [AuditLogEntry] = []
    public var availableAppUpdate: AppReleaseInfo?
    public var availableKernelUpdate: KernelReleaseInfo?
    public var bannerError: String?
    public var bannerInfo: String?
    public var showOnboarding: Bool = false

    // Runtime clients (OpenList + standalone WebDAV)
    private var clients: [UUID: OpenListClient] = [:]
    private var webdavClients: [UUID: WebDAVClient] = [:]
    private var syncTimerTask: Task<Void, Never>?

    public init(container: SharedContainer = SharedContainer()) {
        self.container = container
        self.configStore = ConfigurationStore(container: container)
        self.credentialStore = KeychainStore(container: container)
        self.database = try? MetadataDatabase(databaseURL: container.databaseURL)
        self.processManager = OpenListProcessManager(container: container)
        self.kernelUpdateManager = KernelUpdateManager(container: container, processManager: processManager)
        self.appUpdateManager = AppUpdateManager()

        if let db = self.database {
            self.syncEngine = SyncEngine(database: db, container: container)
            self.transferEngine = TransferEngine(database: db, container: container)
        } else {
            self.syncEngine = nil
            self.transferEngine = nil
        }
    }

    public var selectedSite: SiteProfile? {
        sites.first { $0.id == selectedSiteID } ?? sites.first
    }

    public var currentPathIsReadOnlyProtected: Bool {
        selectedSite?.isPathProtectedReadOnly(currentPath) ?? false
    }

    public var canModifyCurrentDirectory: Bool {
        currentDirectoryCanWrite && !currentPathIsReadOnlyProtected
    }

    public var activeTransferCount: Int {
        transfers.filter { $0.state == .running || $0.state == .queued || $0.state == .verifying }.count
    }

    public var unresolvedConflictCount: Int {
        conflicts.filter { !$0.resolved }.count
    }

    public var aggregatedCloudCapacity: (used: Int64, total: Int64, reportedCount: Int) {
        var used: Int64 = 0
        var total: Int64 = 0
        var count = 0
        for mounts in storagesBySite.values {
            for mount in mounts {
                if let t = mount.totalSpaceBytes, t > 0 {
                    total += t
                    used += mount.usedSpaceBytes ?? 0
                    count += 1
                }
            }
        }
        return (used, total, count)
    }

    // MARK: - Bootstrap

    public func bootstrap() async {
        settings = await configStore.loadSettings()
        sites = await configStore.loadSites()
        installedKernelVersion = await processManager.installedKernelVersion()
        databaseBackups = processManager.configManager.listBackups()
        mountedWebDAVVolumes = WebDAVMountManager.listMountedWebDAVVolumes()
        lanIPAddress = WebDAVMountManager.localLANIPAddress()

        await processManager.setCallbacks(
            onStateChange: { [weak self] newState in
                Task { @MainActor in self?.localServiceState = newState }
            },
            onLogLine: { [weak self] line in
                Task { @MainActor in
                    guard let self else { return }
                    self.localServiceLogs.append(line)
                    if self.localServiceLogs.count > 1000 {
                        self.localServiceLogs.removeFirst(self.localServiceLogs.count - 1000)
                    }
                }
            }
        )

        if let transferEngine {
            await transferEngine.setUpdateCallback { [weak self] updated in
                Task { @MainActor in
                    guard let self else { return }
                    self.transfers = updated
                    let speeds = await transferEngine.currentTransferSpeeds()
                    self.uploadSpeedBps = speeds.uploadBytesPerSec
                    self.downloadSpeedBps = speeds.downloadBytesPerSec
                }
            }
            await transferEngine.setCompletionCallback { [weak self] finished in
                Task { @MainActor in
                    guard let self else { return }
                    if self.settings.notifyOnTransferComplete && finished.totalBytes >= 1024 * 1024 {
                        SystemNotificationManager.notify(
                            title: "OpenList Drive 传输完成",
                            body: "\(finished.kind.displayName)已完成：\(finished.fileName)"
                        )
                    }
                }
            }
            await transferEngine.configure(
                maxConcurrent: max(settings.maxConcurrentUploads, settings.maxConcurrentDownloads),
                uploadSpeedLimitKBps: settings.uploadSpeedLimitKBps,
                downloadSpeedLimitKBps: settings.downloadSpeedLimitKBps,
                verifyChecksums: settings.verifyChecksumWhenSupported
            )
            try? await transferEngine.restorePersistedTasks()
        }

        if let syncEngine {
            await syncEngine.updateSettings(settings)
            await syncEngine.setStatusCallback { [weak self] newStatus in
                Task { @MainActor in
                    guard let self else { return }
                    let prev = self.syncStatus
                    self.syncStatus = newStatus
                    if newStatus != prev {
                        if newStatus == .pausedAuthExpired && self.settings.notifyOnAuthExpired {
                            SystemNotificationManager.notify(title: "OpenList Drive", body: "站点认证已过期，同步已自动暂停")
                        } else if newStatus == .pausedMassDeleteGuard && self.settings.notifyOnSyncError {
                            SystemNotificationManager.notify(title: "OpenList Drive 安全保护", body: "检测到异常批量删除，同步已暂停等待确认")
                        } else if newStatus == .error && self.settings.notifyOnSyncError {
                            SystemNotificationManager.notify(title: "OpenList Drive", body: "同步过程中发生错误，请打开客户端查看详情")
                        }
                    }
                }
            }
        }

        if sites.isEmpty {
            let local = SiteProfile.defaultLocal(port: settings.localOpenListPort)
            sites = [local]
            try? await configStore.saveSites(sites)
            if !settings.hasCompletedOnboarding {
                showOnboarding = true
            }
        }
        selectedSiteID = sites.first?.id

        if (settings.operationMode == .localServer || settings.operationMode == .hybrid) && settings.localOpenListAutoStart {
            await startLocalOpenList()
        }

        for site in sites where site.enabled {
            await connectSite(site)
        }

        await refreshLocalMetadataSnapshots()
        await syncEngine?.startAllWatchers()
        startPeriodicSyncLoop()

        if let site = selectedSite {
            await loadDirectory(path: site.rootPath, recordHistory: false, refresh: false)
        }
    }

    // MARK: - Local OpenList Service Control

    public func startLocalOpenList(initialPassword: String? = nil) async {
        do {
            var effectivePassword = initialPassword
            if let localSite = sites.first(where: { $0.isLocal }) {
                let stored = try? credentialStore.load(for: localSite.id)
                if effectivePassword == nil || effectivePassword?.isEmpty == true {
                    if let existingPwd = stored?.password, !existingPwd.isEmpty {
                        effectivePassword = existingPwd
                    } else {
                        let generated = "OpenList-\(UUID().uuidString.prefix(8))"
                        effectivePassword = generated
                        try? credentialStore.save(SiteCredentials(password: generated, token: nil), for: localSite.id)
                    }
                } else if let pwd = effectivePassword {
                    try? credentialStore.save(SiteCredentials(password: pwd, token: nil), for: localSite.id)
                }
            }

            try await processManager.start(
                port: settings.localOpenListPort,
                allowLAN: settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing,
                initialAdminPassword: effectivePassword
            )
            installedKernelVersion = await processManager.installedKernelVersion()
            if let localSite = sites.first(where: { $0.isLocal }) {
                await connectSite(localSite)
                // If OpenList cached a first-boot random password in memory before `admin set` completed,
                // restart once cleanly so the configured password takes effect immediately.
                if let updatedLocal = sites.first(where: { $0.id == localSite.id }),
                   updatedLocal.authState.blocksSync,
                   let pwd = effectivePassword, !pwd.isEmpty {
                    try? await processManager.setAdminPassword(pwd)
                    try? await processManager.restart(
                        port: settings.localOpenListPort,
                        allowLAN: settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing
                    )
                    await connectSite(updatedLocal)
                }
                if settings.autoMountLocalWebDAV {
                    await mountSiteInFinderWebDAV(localSite)
                }
            }
            let bindHost = (settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing) ? "0.0.0.0" : "127.0.0.1"
            bannerInfo = "本地 OpenList 服务已启动（监听 \(bindHost):\(settings.localOpenListPort)）"
        } catch {
            bannerError = "启动本地 OpenList 失败: \(error.localizedDescription)"
        }
    }

    public func currentLocalAdminPassword() -> String? {
        guard let localSite = sites.first(where: { $0.isLocal }) else { return nil }
        let pwd = try? credentialStore.load(for: localSite.id)?.password
        return (pwd?.isEmpty == false) ? pwd : nil
    }

    public func resetLocalAdminPassword(_ newPassword: String) async {
        let trimmed = newPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try await processManager.setAdminPassword(trimmed)
            if let localSite = sites.first(where: { $0.isLocal }) {
                try? credentialStore.save(SiteCredentials(password: trimmed, token: nil), for: localSite.id)
                await connectSite(localSite)
            }
            bannerInfo = "已重置本地 OpenList 管理员 (admin) 密码并自动重新登录"
        } catch {
            bannerError = "重置本地管理员密码失败: \(error.localizedDescription)"
        }
    }

    public func stopLocalOpenList() async {
        await processManager.stop()
        bannerInfo = "本地 OpenList 服务已停止"
    }

    public func restartLocalOpenList() async {
        do {
            try await processManager.restart(
                port: settings.localOpenListPort,
                allowLAN: settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing
            )
            bannerInfo = "本地 OpenList 服务已重启"
        } catch {
            bannerError = "重启本地 OpenList 失败: \(error.localizedDescription)"
        }
    }

    public func createLocalDatabaseBackup(reason: String = "manual") {
        do {
            let info = try processManager.configManager.createBackup(reason: reason)
            databaseBackups = processManager.configManager.listBackups()
            bannerInfo = "数据库备份已创建: \(info.folderURL.lastPathComponent)"
        } catch {
            bannerError = "创建数据库备份失败: \(error.localizedDescription)"
        }
    }

    public func restoreLocalDatabaseBackup(_ backup: DatabaseBackupInfo) async {
        let wasRunning = localServiceState == .running
        if wasRunning { await processManager.stop() }
        do {
            try processManager.configManager.restoreBackup(backup)
            if wasRunning {
                try await processManager.start(
                    port: settings.localOpenListPort,
                    allowLAN: settings.localOpenListAllowLAN || settings.enableLANWebDAVSharing
                )
            }
            bannerInfo = "已一键恢复备份: \(backup.folderURL.lastPathComponent)"
        } catch {
            bannerError = "恢复备份失败: \(error.localizedDescription)"
        }
    }

    // MARK: - Site & Account Management (Local OpenList + Remote OpenList + Standalone WebDAV)

    public func addOrUpdateSite(_ site: SiteProfile, password: String?, token: String? = nil) async {
        if let idx = sites.firstIndex(where: { $0.id == site.id }) {
            sites[idx] = site
        } else {
            sites.append(site)
        }
        try? await configStore.saveSites(sites)

        if let password, !password.isEmpty || (token != nil && !(token!.isEmpty)) {
            let existing = try? credentialStore.load(for: site.id)
            let creds = SiteCredentials(
                password: password.isEmpty ? (existing?.password ?? "") : password,
                token: token ?? existing?.token,
                tokenUpdatedAt: token != nil ? Date() : existing?.tokenUpdatedAt
            )
            try? credentialStore.save(creds, for: site.id)
        }

        if selectedSiteID == nil { selectedSiteID = site.id }
        await connectSite(site)
    }

    public func removeSite(_ site: SiteProfile) async {
        sites.removeAll { $0.id == site.id }
        try? await configStore.saveSites(sites)
        try? credentialStore.delete(for: site.id)
        clients.removeValue(forKey: site.id)
        webdavClients.removeValue(forKey: site.id)
        if selectedSiteID == site.id {
            selectedSiteID = sites.first?.id
        }
    }

    public func toggleReadOnlyStorage(siteID: UUID, mountPath: String) async {
        guard let idx = sites.firstIndex(where: { $0.id == siteID }) else { return }
        let norm = OpenListPath.normalize(mountPath)
        if sites[idx].readOnlyStoragePaths.contains(norm) {
            sites[idx].readOnlyStoragePaths.removeAll { $0 == norm }
            bannerInfo = "已解除「\(norm)」的只读保护"
        } else {
            sites[idx].readOnlyStoragePaths.append(norm)
            bannerInfo = "已为「\(norm)」开启逐存储只读保护（阻止写入、重命名与删除）"
        }
        try? await configStore.saveSites(sites)
    }

    public func connectSite(_ site: SiteProfile) async {
        guard let baseURL = site.baseURL else {
            updateSiteAuthState(site.id, state: .unreachable)
            return
        }
        let creds = try? credentialStore.load(for: site.id)

        // Standalone WebDAV server connection
        if site.isWebDAV {
            let dav = WebDAVClient(
                baseURL: baseURL,
                username: site.username,
                password: creds?.password ?? "",
                timeoutSeconds: settings.requestTimeoutSeconds
            )
            webdavClients[site.id] = dav
            await transferEngine?.registerWebDAVClient(dav, for: site.id)
            if await dav.ping() {
                updateSiteAuthState(site.id, state: .authenticated, connectedAt: Date())
            } else {
                updateSiteAuthState(site.id, state: .unreachable)
            }
            return
        }

        // OpenList server connection (Local or Remote)
        let client = OpenListClient(
            baseURL: baseURL,
            token: creds?.token,
            proxyMode: settings.proxyMode,
            proxyHost: settings.proxyHost,
            proxyPort: settings.proxyPort,
            timeoutSeconds: settings.requestTimeoutSeconds
        )
        clients[site.id] = client
        await syncEngine?.registerClient(client, for: site.id)
        await transferEngine?.registerClient(client, for: site.id)

        guard await client.ping() else {
            updateSiteAuthState(site.id, state: .unreachable)
            return
        }

        do {
            if let token = creds?.token, !token.isEmpty {
                await client.setToken(token)
            } else if let pwd = creds?.password, !pwd.isEmpty {
                let newToken = try await client.login(username: site.username, password: pwd)
                try? credentialStore.save(SiteCredentials(password: pwd, token: newToken, tokenUpdatedAt: Date()), for: site.id)
            }

            let user = try await client.me()
            userInfoBySite[site.id] = user
            updateSiteAuthState(site.id, state: .authenticated, connectedAt: Date())

            if user.isAdmin, let storages = try? await client.listStorages() {
                storagesBySite[site.id] = storages
            }
        } catch let olErr as OpenListError where olErr.isAuthFailure {
            if let pwd = creds?.password, !pwd.isEmpty {
                do {
                    let newToken = try await client.login(username: site.username, password: pwd)
                    try? credentialStore.save(SiteCredentials(password: pwd, token: newToken, tokenUpdatedAt: Date()), for: site.id)
                    let user = try await client.me()
                    userInfoBySite[site.id] = user
                    updateSiteAuthState(site.id, state: .authenticated, connectedAt: Date())
                    if user.isAdmin, let storages = try? await client.listStorages() {
                        storagesBySite[site.id] = storages
                    }
                    return
                } catch {
                    updateSiteAuthState(site.id, state: .expired)
                    if settings.autoPauseOnAuthFailure {
                        await syncEngine?.pause()
                        syncStatus = .pausedAuthExpired
                    }
                    return
                }
            }
            updateSiteAuthState(site.id, state: .expired)
            if settings.autoPauseOnAuthFailure {
                await syncEngine?.pause()
                syncStatus = .pausedAuthExpired
            }
        } catch {
            updateSiteAuthState(site.id, state: .unreachable)
        }
    }

    private func updateSiteAuthState(_ siteID: UUID, state: SiteAuthState, connectedAt: Date? = nil) {
        if let idx = sites.firstIndex(where: { $0.id == siteID }) {
            sites[idx].authState = state
            if let connectedAt { sites[idx].lastConnectedAt = connectedAt }
            Task { try? await configStore.saveSites(sites) }
        }
        // Automatically recover SyncEngine whenever no enabled site is blocked by auth failure!
        let hasAnyAuthBlockedSite = sites.contains { $0.enabled && $0.authState.blocksSync }
        if !hasAnyAuthBlockedSite && syncStatus == .pausedAuthExpired {
            syncStatus = .idle
            if let engine = syncEngine {
                Task { await engine.resume() }
            }
        }
    }

    public func reconnectAllSitesAndResumeSync() async {
        for site in sites where site.enabled {
            await connectSite(site)
        }
        let hasBlocked = sites.contains { $0.enabled && $0.authState.blocksSync }
        if !hasBlocked {
            await syncEngine?.resume()
            syncStatus = .idle
            bannerInfo = "站点已重新认证，同步引擎已恢复"
        }
    }

    public func client(for siteID: UUID) -> OpenListClient? { clients[siteID] }
    public func webdavClient(for siteID: UUID) -> WebDAVClient? { webdavClients[siteID] }

    // MARK: - File Browser + Back/Forward History + Global Search

    public func selectSite(_ site: SiteProfile) async {
        selectedSiteID = site.id
        backStack.removeAll()
        forwardStack.removeAll()
        currentPath = site.rootPath
        selectedItemPaths.removeAll()
        inspectedItem = nil
        MediaCoverCache.shared.reset()
        await loadDirectory(path: site.rootPath, recordHistory: false, refresh: false)
        await refreshSiteFavoritesAndRecents(siteID: site.id)
    }

    public func loadDirectory(path: String, recordHistory: Bool = true, refresh: Bool = false) async {
        guard let site = selectedSite else {
            directoryItems = []
            return
        }
        let normPath = OpenListPath.normalize(path)
        if recordHistory && normPath != currentPath {
            backStack.append(currentPath)
            forwardStack.removeAll()
        }
        currentPath = normPath
        isLoadingDirectory = true
        defer { isLoadingDirectory = false }

        if refresh { MediaCoverCache.shared.reset() }

        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                let listing = try await dav.listDirectory(path: normPath)
                directoryItems = listing.items
                currentProvider = "WebDav"
                currentDirectoryCanWrite = true
            } else if let client = clients[site.id] {
                let listing = try await client.listAllEntries(path: normPath, refresh: refresh)
                directoryItems = listing.items
                currentProvider = listing.provider
                currentDirectoryCanWrite = listing.canWrite
            } else {
                directoryItems = []
            }
            await refreshSiteFavoritesAndRecents(siteID: site.id)
        } catch let olErr as OpenListError where olErr.isAuthFailure {
            updateSiteAuthState(site.id, state: .expired)
            bannerError = "站点「\(site.name)」认证已失效，请检查密码或重新连接"
        } catch {
            bannerError = "加载目录失败: \(error.localizedDescription)"
        }
    }

    public func goBack() async {
        guard let prev = backStack.popLast() else { return }
        forwardStack.append(currentPath)
        await loadDirectory(path: prev, recordHistory: false, refresh: false)
    }

    public func goForward() async {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(currentPath)
        await loadDirectory(path: next, recordHistory: false, refresh: false)
    }

    public func performSearch() async {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            await loadDirectory(path: currentPath, recordHistory: false, refresh: false)
            return
        }
        guard let site = selectedSite, let client = clients[site.id] else {
            // Local filter fallback for standalone WebDAV
            directoryItems = directoryItems.filter { $0.name.localizedCaseInsensitiveContains(query) }
            return
        }
        isSearching = true
        defer { isSearching = false }
        let searchParent = searchScopeGlobal ? "/" : currentPath
        do {
            directoryItems = try await client.search(parent: searchParent, keywords: query)
        } catch {
            bannerError = "搜索失败（如需全盘索引搜索，请在 OpenList 后台 → 索引中开启）: \(error.localizedDescription)"
        }
    }

    public func createFolder(named name: String) async {
        guard let site = selectedSite, canModifyCurrentDirectory else {
            bannerError = "当前目录受只读保护或无写入权限"
            return
        }
        let target = OpenListPath.joining(currentPath, name)
        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                try await dav.mkdir(path: target)
            } else if let client = clients[site.id] {
                try await client.mkdir(path: target)
            }
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
        } catch {
            bannerError = "新建目录失败: \(error.localizedDescription)"
        }
    }

    public func renameItem(_ item: RemoteFileItem, to newName: String) async {
        guard let site = selectedSite, !site.isPathProtectedReadOnly(item.path) else {
            bannerError = "该存储已启用只读保护，禁止重命名"
            return
        }
        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                let dst = OpenListPath.joining(item.parentPath, newName)
                try await dav.move(from: item.path, to: dst)
            } else if let client = clients[site.id] {
                try await client.rename(path: item.path, newName: newName)
            }
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
        } catch {
            bannerError = "重命名失败: \(error.localizedDescription)"
        }
    }

    public func moveItems(_ items: [RemoteFileItem], toDestinationDir dstDir: String) async {
        guard let site = selectedSite, !items.isEmpty else { return }
        let normDst = OpenListPath.normalize(dstDir)
        guard !site.isPathProtectedReadOnly(normDst) else {
            bannerError = "目标路径受只读保护，禁止移入"
            return
        }
        let grouped = Dictionary(grouping: items, by: { $0.parentPath })
        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                for item in items {
                    try await dav.move(from: item.path, to: OpenListPath.joining(normDst, item.name))
                }
            } else if let client = clients[site.id] {
                for (srcDir, group) in grouped {
                    try await client.move(srcDir: srcDir, dstDir: normDst, names: group.map(\.name))
                }
            }
            selectedItemPaths.removeAll()
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
            bannerInfo = "已移动 \(items.count) 项到 \(normDst)"
        } catch {
            bannerError = "移动失败: \(error.localizedDescription)"
        }
    }

    public func deleteItems(_ items: [RemoteFileItem]) async {
        guard let site = selectedSite, !items.isEmpty else { return }
        if items.contains(where: { site.isPathProtectedReadOnly($0.path) }) {
            bannerError = "所选项目包含只读保护存储中的文件，已拦截删除操作"
            return
        }
        let grouped = Dictionary(grouping: items, by: { $0.parentPath })
        do {
            if site.isWebDAV, let dav = webdavClients[site.id] {
                for item in items { try await dav.remove(path: item.path) }
            } else if let client = clients[site.id] {
                for (dir, group) in grouped {
                    try await client.remove(dir: dir, names: group.map(\.name))
                }
            }
            selectedItemPaths.removeAll()
            await loadDirectory(path: currentPath, recordHistory: false, refresh: true)
        } catch {
            bannerError = "删除失败: \(error.localizedDescription)"
        }
    }

    // MARK: - Uploads & Downloads (Single, Batch, Recursive Folder!)

    public func uploadLocalURLs(_ urls: [URL], into remoteDir: String? = nil) async {
        guard let site = selectedSite, let transferEngine else { return }
        let dstDir = OpenListPath.normalize(remoteDir ?? currentPath)
        guard !site.isPathProtectedReadOnly(dstDir) else {
            bannerError = "目标存储已开启只读保护，禁止上传"
            return
        }
        var totalFiles = 0
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let uploaded = (try? await transferEngine.enqueueFolderUpload(
                    localFolderURL: url,
                    destinationSiteID: site.id,
                    remoteParentDir: dstDir,
                    ignorePatterns: settings.defaultIgnorePatterns
                )) ?? 0
                totalFiles += uploaded
            } else {
                let remotePath = OpenListPath.joining(dstDir, url.lastPathComponent)
                _ = try? await transferEngine.enqueueUpload(localFileURL: url, destinationSiteID: site.id, remotePath: remotePath)
                totalFiles += 1
            }
        }
        bannerInfo = "已将 \(totalFiles) 个文件加入并行上传队列"
    }

    public func downloadItem(_ item: RemoteFileItem, to destinationURL: URL) async {
        guard let site = selectedSite, let transferEngine else { return }
        if item.isDir {
            do {
                let count = try await transferEngine.enqueueFolderDownload(
                    sourceSiteID: site.id,
                    remoteDir: item.path,
                    destinationLocalParent: destinationURL
                )
                bannerInfo = "已将目录「\(item.name)」内 \(count) 个文件加入递归下载队列"
            } catch {
                bannerError = "递归目录下载失败: \(error.localizedDescription)"
            }
        } else {
            _ = try? await transferEngine.enqueueDownload(
                sourceSiteID: site.id,
                remotePath: item.path,
                destinationLocalURL: destinationURL,
                totalBytes: item.size
            )
            try? await database?.recordRecentAccess(siteID: site.id, remotePath: item.path, name: item.name, isDir: false)
            bannerInfo = "已将「\(item.name)」加入下载队列"
        }
    }

    public func downloadItemToDefaultFolder(_ item: RemoteFileItem) async {
        let baseDir = URL(fileURLWithPath: settings.defaultDownloadDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let target = item.isDir ? baseDir : baseDir.appendingPathComponent(item.name)
        await downloadItem(item, to: target)
    }

    public func downloadItemsBatch(_ items: [RemoteFileItem]) async {
        for item in items {
            await downloadItemToDefaultFolder(item)
        }
    }

    public func migrateItemCrossDrive(
        _ item: RemoteFileItem,
        toSiteID: UUID,
        destinationDir: String,
        deleteSourceAfterVerifiedCopy: Bool
    ) async {
        guard let srcSite = selectedSite, let transferEngine else { return }
        if deleteSourceAfterVerifiedCopy && srcSite.isPathProtectedReadOnly(item.path) {
            bannerError = "源存储受只读保护，已阻止迁移删源（仅支持复制）"
            return
        }
        if let dstSite = sites.first(where: { $0.id == toSiteID }), dstSite.isPathProtectedReadOnly(destinationDir) {
            bannerError = "目标存储受只读保护，禁止写入"
            return
        }
        let dstPath = OpenListPath.joining(destinationDir, item.name)
        _ = try? await transferEngine.enqueueCrossDriveTransfer(
            sourceSiteID: srcSite.id,
            sourcePath: item.path,
            destinationSiteID: toSiteID,
            destinationPath: dstPath,
            deleteSourceAfterVerifiedCopy: deleteSourceAfterVerifiedCopy,
            totalBytes: item.size
        )
        bannerInfo = deleteSourceAfterVerifiedCopy
            ? "已创建跨网盘安全迁移任务（复制校验通过后才删源）"
            : "已创建跨网盘复制任务"
    }

    public func quickLookItem(_ item: RemoteFileItem) async {
        guard !item.isDir, let site = selectedSite else { return }
        do {
            container.ensureSiteDirectories(for: site.id)
            let previewURL = container.siteCacheURL(for: site.id).appendingPathComponent("ql-\(item.name)")
            if site.isWebDAV, let dav = webdavClients[site.id] {
                try await dav.downloadFile(remotePath: item.path, destinationURL: previewURL)
            } else if let client = clients[site.id] {
                _ = try await client.downloadFileStream(remotePath: item.path, destinationURL: previewURL)
            } else {
                return
            }
            try? await database?.recordRecentAccess(siteID: site.id, remotePath: item.path, name: item.name, isDir: false)
            QuickLookCoordinator.shared.preview(urls: [previewURL])
        } catch {
            bannerError = "Quick Look 预览下载失败: \(error.localizedDescription)"
        }
    }

    public func copyShareLink(for item: RemoteFileItem) async {
        guard let site = selectedSite, let client = clients[site.id] else { return }
        do {
            let full = try await client.getItem(path: item.path)
            let link: String
            if let raw = full.rawURL, !raw.isEmpty {
                link = raw
            } else if let base = site.baseURL {
                let encoded = item.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.path
                link = base.absoluteString + "/d" + encoded + (full.sign.isEmpty ? "" : "?sign=\(full.sign)")
            } else {
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link, forType: .string)
            bannerInfo = "已复制「\(item.name)」的分享直链"
        } catch {
            bannerError = "生成分享链接失败: \(error.localizedDescription)"
        }
    }

    public func toggleFavorite(_ item: RemoteFileItem) async {
        guard let site = selectedSite, let database else { return }
        let newState = !favorites.contains(item.path)
        try? await database.setFavorite(siteID: site.id, remotePath: item.path, isFavorite: newState)
        await refreshSiteFavoritesAndRecents(siteID: site.id)
    }

    // MARK: - Zero-Signing Finder Integration (Native WebDAV Mount + Synced Local Folders)

    public func refreshMountedWebDAVVolumes() {
        mountedWebDAVVolumes = WebDAVMountManager.listMountedWebDAVVolumes()
        lanIPAddress = WebDAVMountManager.localLANIPAddress()
    }

    public func mountSiteInFinderWebDAV(_ site: SiteProfile) async {
        guard let url = site.webDAVEndpointURL else {
            bannerError = "站点缺少有效的 WebDAV 地址"
            return
        }
        let creds = try? credentialStore.load(for: site.id)
        do {
            try await WebDAVMountManager.mountInFinder(
                webDAVURL: url,
                username: site.username,
                password: creds?.password ?? ""
            )
            refreshMountedWebDAVVolumes()
            bannerInfo = "已通过原生 WebDAV 将「\(site.name)」挂载至访达 /Volumes"
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func unmountWebDAVVolume(_ vol: MountedWebDAVVolume) async {
        do {
            try await WebDAVMountManager.unmountVolume(at: vol.mountPoint)
            refreshMountedWebDAVVolumes()
            bannerInfo = "已安全卸载访达卷：\(vol.name)"
        } catch {
            bannerError = "卸载失败: \(error.localizedDescription)"
        }
    }

    public func openPrimaryDriveInFinder() {
        refreshMountedWebDAVVolumes()
        if let firstVol = mountedWebDAVVolumes.first {
            NSWorkspace.shared.open(URL(fileURLWithPath: firstVol.mountPoint))
            return
        }
        if let firstSync = folderSyncTasks.first {
            NSWorkspace.shared.open(URL(fileURLWithPath: firstSync.localFolderPath))
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: settings.defaultDownloadDirectory))
    }

    // MARK: - Sync & Cache Actions

    public func addFolderSyncTask(_ task: FolderSyncTask) async {
        guard let syncEngine else { return }
        do {
            try await syncEngine.addFolderSyncTask(task)
            await refreshLocalMetadataSnapshots()
            bannerInfo = "已添加本地目录同步任务「\(task.name)」"
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func removeFolderSyncTask(_ task: FolderSyncTask) async {
        guard let syncEngine else { return }
        try? await syncEngine.removeFolderSyncTask(id: task.id)
        await refreshLocalMetadataSnapshots()
    }

    public func triggerManualSyncAll() async {
        guard let syncEngine else { return }
        for task in folderSyncTasks where task.enabled {
            let summary = try? await syncEngine.runFolderSync(task: task, forceRemoteRefresh: true)
            if let summary, summary.conflictCount > 0, settings.notifyOnConflict {
                SystemNotificationManager.notify(
                    title: "OpenList Drive 冲突保护",
                    body: "任务「\(task.name)」检测到 \(summary.conflictCount) 个并发冲突，已自动保留冲突副本"
                )
            }
        }
        await refreshLocalMetadataSnapshots()
    }

    public func togglePauseSync() async {
        guard let syncEngine else { return }
        if syncStatus == .pausedByUser {
            await syncEngine.resume()
        } else {
            await syncEngine.pause()
        }
    }

    public func approveMassDeletion(for taskID: UUID) async {
        guard let syncEngine else { return }
        await syncEngine.approvePendingMassDeletion(for: taskID)
        if let task = folderSyncTasks.first(where: { $0.id == taskID }) {
            _ = try? await syncEngine.runFolderSync(task: task, forceRemoteRefresh: true)
        }
        await refreshLocalMetadataSnapshots()
    }

    public func resolveConflict(_ conflict: SyncConflictRecord) async {
        guard let database else { return }
        var updated = conflict
        updated.resolved = true
        try? await database.saveConflict(updated)
        await refreshLocalMetadataSnapshots()
    }

    public func clearSafeCacheForAllSites() async {
        guard let syncEngine else { return }
        var totalEvicted = 0
        var totalProtected = 0
        var totalFreed: Int64 = 0
        for site in sites {
            if let res = try? await syncEngine.cacheManager.clearSafeCache(siteID: site.id) {
                totalEvicted += res.evictedCount
                totalProtected += res.protectedCount
                totalFreed += res.freedBytes
            }
        }
        cacheUsageBytes = await syncEngine.cacheManager.cacheUsageBytes()
        bannerInfo = "已安全清理 \(totalEvicted) 个缓存文件（释放 \(Formatters.byteCount(totalFreed))），已保护 \(totalProtected) 个未上传/离线文件"
    }

    // MARK: - Settings & Updates

    public func saveSettings() async {
        try? await configStore.saveSettings(settings)
        await syncEngine?.updateSettings(settings)
        await transferEngine?.configure(
            maxConcurrent: max(settings.maxConcurrentUploads, settings.maxConcurrentDownloads),
            uploadSpeedLimitKBps: settings.uploadSpeedLimitKBps,
            downloadSpeedLimitKBps: settings.downloadSpeedLimitKBps,
            verifyChecksums: settings.verifyChecksumWhenSupported
        )
        applyTheme()
    }

    public func applyTheme() {
        switch settings.theme {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    public func checkKernelUpdate() async {
        do {
            availableKernelUpdate = try await kernelUpdateManager.checkForKernelUpdate()
            if let release = availableKernelUpdate {
                bannerInfo = "发现 OpenList 内核版本 \(release.version)"
            }
        } catch {
            bannerError = "检查内核更新失败: \(error.localizedDescription)"
        }
    }

    public func checkAppUpdate() async {
        do {
            availableAppUpdate = try await appUpdateManager.checkForUpdates(feedURLString: settings.appUpdateFeedURL)
            if let rel = availableAppUpdate {
                bannerInfo = "发现新版本 OpenList Drive \(rel.version)"
            } else {
                bannerInfo = "当前已是最新版本"
            }
        } catch {
            bannerError = error.localizedDescription
        }
    }

    public func openWebAdmin() {
        guard let site = selectedSite ?? sites.first(where: { $0.isLocal }),
              let url = site.baseURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Periodic Background Refresh

    private func startPeriodicSyncLoop() {
        syncTimerTask?.cancel()
        syncTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = max(10, self.settings.syncIntervalSeconds)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if self.syncStatus != .pausedByUser && self.syncStatus != .pausedAuthExpired && self.syncStatus != .pausedMassDeleteGuard {
                    await self.triggerManualSyncAll()
                }
            }
        }
    }

    public func refreshLocalMetadataSnapshots() async {
        if let database {
            folderSyncTasks = (try? await database.fetchFolderSyncTasks()) ?? []
            conflicts = (try? await database.fetchConflicts(includeResolved: false)) ?? []
            auditLogs = (try? await database.fetchAuditLogs(limit: 150)) ?? []
        }
        if let syncEngine {
            cacheUsageBytes = await syncEngine.cacheManager.cacheUsageBytes()
        }
        databaseBackups = processManager.configManager.listBackups()
        refreshMountedWebDAVVolumes()
    }

    private func refreshSiteFavoritesAndRecents(siteID: UUID) async {
        guard let database else { return }
        let favList = (try? await database.fetchFavorites(siteID: siteID)) ?? []
        favorites = Set(favList)
        recentItems = (try? await database.fetchRecentItems(siteID: siteID, limit: 50)) ?? []
    }
}
