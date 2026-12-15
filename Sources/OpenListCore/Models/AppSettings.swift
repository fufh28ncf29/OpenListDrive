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

    // 4. Local Cache
    public var cacheLimitGB: Double = 20.0
    public var autoEvictUnpinnedDays: Int = 14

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
}
