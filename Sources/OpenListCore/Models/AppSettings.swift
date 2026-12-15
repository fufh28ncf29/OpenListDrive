import Foundation

public enum ProxyMode: String, Codable, CaseIterable, Sendable {
    case system
    case none
    case customHTTP
    case customSOCKS5

    public var displayName: String {
        switch self {
        case .system: return "跟随 macOS 系统代理"
        case .none: return "不使用代理"
        case .customHTTP: return "自定义 HTTP/HTTPS 代理"
        case .customSOCKS5: return "自定义 SOCKS5 代理"
        }
    }
}

public enum AppThemePreference: String, Codable, CaseIterable, Sendable {
    case system
    case light
    case dark

    public var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// Complete user settings model covering all Settings Center sections (zero Apple Developer signing dependencies).
public struct AppSettings: Codable, Hashable, Sendable {
    // 1. General
    public var operationMode: OperationMode = .hybrid
    public var launchAtLogin: Bool = false
    public var showMenuBarIcon: Bool = true
    public var keepRunningWhenWindowClosed: Bool = true
    public var theme: AppThemePreference = .system
    public var hasCompletedOnboarding: Bool = false

    // 2. Sync
    public var syncIntervalSeconds: TimeInterval = 30
    public var massDeleteThresholdCount: Int = 20
    public var massDeleteThresholdRatio: Double = 0.35
    public var autoPauseOnAuthFailure: Bool = true
    public var preserveConflictCopies: Bool = true
    public var verifyChecksumWhenSupported: Bool = true
    public var defaultIgnorePatterns: [String] = IgnoreRuleMatcher.defaultPatterns

    // 3. Transfers
    public var defaultDownloadDirectory: String = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads").path
    public var maxConcurrentUploads: Int = 3
    public var maxConcurrentDownloads: Int = 4
    public var uploadSpeedLimitKBps: Int = 0   // 0 = unlimited
    public var downloadSpeedLimitKBps: Int = 0 // 0 = unlimited
    public var maxRetryCount: Int = 3
    public var enableResumableDownloads: Bool = true

    // 4. Local Cache & Local Directory Indexing & Smart Media
    public var cacheLimitGB: Double = 20.0
    public var autoEvictUnpinnedDays: Int = 14
    public var enableLocalDirectoryIndex: Bool = true
    public var localIndexTTLSeconds: TimeInterval = 180
    public var enableSmartMediaSidecars: Bool = true
    public var enableVideoFrameThumbnails: Bool = true

    // 5. Finder WebDAV & Sync Integration (Zero Developer-Signing Required)
    public var autoMountLocalWebDAV: Bool = false
    public var enableLANWebDAVSharing: Bool = false

    // 6. Network & Proxy
    public var proxyMode: ProxyMode = .system
    public var proxyHost: String = ""
    public var proxyPort: Int = 7890
    public var requestTimeoutSeconds: TimeInterval = 30

    // 7. Security & Privacy
    public var clearTempFilesOnExit: Bool = false
    public var allowSelfSignedLocalTLS: Bool = false

    // 8. OpenList Kernel
    public var localOpenListAutoStart: Bool = true
    public var localOpenListPort: Int = 5244
    public var localOpenListAllowLAN: Bool = false
    public var autoBackupDatabaseBeforeKernelUpgrade: Bool = true
    public var kernelReleaseChannel: String = "stable"

    // 9. Notifications
    public var notifyOnSyncError: Bool = true
    public var notifyOnConflict: Bool = true
    public var notifyOnAuthExpired: Bool = true
    public var notifyOnTransferComplete: Bool = true

    // 10. Auto Update (Sparkle Appcast 2.0)
    public var autoCheckAppUpdates: Bool = true
    public var appUpdateFeedURL: String = "https://releases.openlistdrive.io/appcast.xml"
    public var autoCheckKernelUpdates: Bool = true

    // 11. Diagnostics
    public var enableVerboseLogging: Bool = false
    public var logRetentionDays: Int = 14

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        operationMode = try c.decodeIfPresent(OperationMode.self, forKey: .operationMode) ?? d.operationMode
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? d.launchAtLogin
        showMenuBarIcon = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon) ?? d.showMenuBarIcon
        keepRunningWhenWindowClosed = try c.decodeIfPresent(Bool.self, forKey: .keepRunningWhenWindowClosed) ?? d.keepRunningWhenWindowClosed
        theme = try c.decodeIfPresent(AppThemePreference.self, forKey: .theme) ?? d.theme
        hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? d.hasCompletedOnboarding

        syncIntervalSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .syncIntervalSeconds) ?? d.syncIntervalSeconds
        massDeleteThresholdCount = try c.decodeIfPresent(Int.self, forKey: .massDeleteThresholdCount) ?? d.massDeleteThresholdCount
        massDeleteThresholdRatio = try c.decodeIfPresent(Double.self, forKey: .massDeleteThresholdRatio) ?? d.massDeleteThresholdRatio
        autoPauseOnAuthFailure = try c.decodeIfPresent(Bool.self, forKey: .autoPauseOnAuthFailure) ?? d.autoPauseOnAuthFailure
        preserveConflictCopies = try c.decodeIfPresent(Bool.self, forKey: .preserveConflictCopies) ?? d.preserveConflictCopies
        verifyChecksumWhenSupported = try c.decodeIfPresent(Bool.self, forKey: .verifyChecksumWhenSupported) ?? d.verifyChecksumWhenSupported
        defaultIgnorePatterns = try c.decodeIfPresent([String].self, forKey: .defaultIgnorePatterns) ?? d.defaultIgnorePatterns

        defaultDownloadDirectory = try c.decodeIfPresent(String.self, forKey: .defaultDownloadDirectory) ?? d.defaultDownloadDirectory
        maxConcurrentUploads = try c.decodeIfPresent(Int.self, forKey: .maxConcurrentUploads) ?? d.maxConcurrentUploads
        maxConcurrentDownloads = try c.decodeIfPresent(Int.self, forKey: .maxConcurrentDownloads) ?? d.maxConcurrentDownloads
        uploadSpeedLimitKBps = try c.decodeIfPresent(Int.self, forKey: .uploadSpeedLimitKBps) ?? d.uploadSpeedLimitKBps
        downloadSpeedLimitKBps = try c.decodeIfPresent(Int.self, forKey: .downloadSpeedLimitKBps) ?? d.downloadSpeedLimitKBps
        maxRetryCount = try c.decodeIfPresent(Int.self, forKey: .maxRetryCount) ?? d.maxRetryCount
        enableResumableDownloads = try c.decodeIfPresent(Bool.self, forKey: .enableResumableDownloads) ?? d.enableResumableDownloads

        cacheLimitGB = try c.decodeIfPresent(Double.self, forKey: .cacheLimitGB) ?? d.cacheLimitGB
        autoEvictUnpinnedDays = try c.decodeIfPresent(Int.self, forKey: .autoEvictUnpinnedDays) ?? d.autoEvictUnpinnedDays
        enableLocalDirectoryIndex = try c.decodeIfPresent(Bool.self, forKey: .enableLocalDirectoryIndex) ?? d.enableLocalDirectoryIndex
        localIndexTTLSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .localIndexTTLSeconds) ?? d.localIndexTTLSeconds
        enableSmartMediaSidecars = try c.decodeIfPresent(Bool.self, forKey: .enableSmartMediaSidecars) ?? d.enableSmartMediaSidecars
        enableVideoFrameThumbnails = try c.decodeIfPresent(Bool.self, forKey: .enableVideoFrameThumbnails) ?? d.enableVideoFrameThumbnails

        autoMountLocalWebDAV = try c.decodeIfPresent(Bool.self, forKey: .autoMountLocalWebDAV) ?? d.autoMountLocalWebDAV
        enableLANWebDAVSharing = try c.decodeIfPresent(Bool.self, forKey: .enableLANWebDAVSharing) ?? d.enableLANWebDAVSharing

        proxyMode = try c.decodeIfPresent(ProxyMode.self, forKey: .proxyMode) ?? d.proxyMode
        proxyHost = try c.decodeIfPresent(String.self, forKey: .proxyHost) ?? d.proxyHost
        proxyPort = try c.decodeIfPresent(Int.self, forKey: .proxyPort) ?? d.proxyPort
        requestTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .requestTimeoutSeconds) ?? d.requestTimeoutSeconds

        clearTempFilesOnExit = try c.decodeIfPresent(Bool.self, forKey: .clearTempFilesOnExit) ?? d.clearTempFilesOnExit
        allowSelfSignedLocalTLS = try c.decodeIfPresent(Bool.self, forKey: .allowSelfSignedLocalTLS) ?? d.allowSelfSignedLocalTLS

        localOpenListAutoStart = try c.decodeIfPresent(Bool.self, forKey: .localOpenListAutoStart) ?? d.localOpenListAutoStart
        localOpenListPort = try c.decodeIfPresent(Int.self, forKey: .localOpenListPort) ?? d.localOpenListPort
        localOpenListAllowLAN = try c.decodeIfPresent(Bool.self, forKey: .localOpenListAllowLAN) ?? d.localOpenListAllowLAN
        autoBackupDatabaseBeforeKernelUpgrade = try c.decodeIfPresent(Bool.self, forKey: .autoBackupDatabaseBeforeKernelUpgrade) ?? d.autoBackupDatabaseBeforeKernelUpgrade
        kernelReleaseChannel = try c.decodeIfPresent(String.self, forKey: .kernelReleaseChannel) ?? d.kernelReleaseChannel

        notifyOnSyncError = try c.decodeIfPresent(Bool.self, forKey: .notifyOnSyncError) ?? d.notifyOnSyncError
        notifyOnConflict = try c.decodeIfPresent(Bool.self, forKey: .notifyOnConflict) ?? d.notifyOnConflict
        notifyOnAuthExpired = try c.decodeIfPresent(Bool.self, forKey: .notifyOnAuthExpired) ?? d.notifyOnAuthExpired
        notifyOnTransferComplete = try c.decodeIfPresent(Bool.self, forKey: .notifyOnTransferComplete) ?? d.notifyOnTransferComplete

        autoCheckAppUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoCheckAppUpdates) ?? d.autoCheckAppUpdates
        appUpdateFeedURL = try c.decodeIfPresent(String.self, forKey: .appUpdateFeedURL) ?? d.appUpdateFeedURL
        autoCheckKernelUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoCheckKernelUpdates) ?? d.autoCheckKernelUpdates

        enableVerboseLogging = try c.decodeIfPresent(Bool.self, forKey: .enableVerboseLogging) ?? d.enableVerboseLogging
        logRetentionDays = try c.decodeIfPresent(Int.self, forKey: .logRetentionDays) ?? d.logRetentionDays
    }
}
