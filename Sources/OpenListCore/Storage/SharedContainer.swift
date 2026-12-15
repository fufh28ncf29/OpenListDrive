import Foundation

/// Resolves application storage directories under `~/Library/Application Support/OpenListDrive`
/// without requiring App Sandbox or Apple Developer Team App Groups provisioning profiles.
/// Enforces strict per-site directory isolation for caches and temporary transfers.
public struct SharedContainer: Sendable {
    public static let appBundleIdentifier = "io.openlistdrive.app"

    public let rootURL: URL

    public init(rootURL: URL? = nil) {
        if let custom = rootURL {
            self.rootURL = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.rootURL = appSupport.appendingPathComponent("OpenListDrive", isDirectory: true)
        }
        ensureBaseDirectories()
    }

    public var configDirectoryURL: URL { rootURL.appendingPathComponent("Config", isDirectory: true) }
    public var databaseURL: URL { rootURL.appendingPathComponent("Database/metadata.sqlite", isDirectory: true) }
    public var logsDirectoryURL: URL { rootURL.appendingPathComponent("Logs", isDirectory: true) }
    public var localOpenListDataURL: URL { rootURL.appendingPathComponent("LocalOpenList/data", isDirectory: true) }
    public var localOpenListBackupsURL: URL { rootURL.appendingPathComponent("LocalOpenList/backups", isDirectory: true) }
    public var kernelDirectoryURL: URL { rootURL.appendingPathComponent("Kernel", isDirectory: true) }
    public var sitesDirectoryURL: URL { rootURL.appendingPathComponent("Sites", isDirectory: true) }

    public func siteRootURL(for siteID: UUID) -> URL {
        sitesDirectoryURL.appendingPathComponent(siteID.uuidString, isDirectory: true)
    }

    public func siteCacheURL(for siteID: UUID) -> URL {
        siteRootURL(for: siteID).appendingPathComponent("Cache", isDirectory: true)
    }

    public func siteTempURL(for siteID: UUID) -> URL {
        siteRootURL(for: siteID).appendingPathComponent("Temp", isDirectory: true)
    }

    public func ensureSiteDirectories(for siteID: UUID) {
        let fm = FileManager.default
        try? fm.createDirectory(at: siteCacheURL(for: siteID), withIntermediateDirectories: true)
        try? fm.createDirectory(at: siteTempURL(for: siteID), withIntermediateDirectories: true)
    }

    private func ensureBaseDirectories() {
        let fm = FileManager.default
        let dirs = [
            rootURL,
            configDirectoryURL,
            databaseURL.deletingLastPathComponent(),
            logsDirectoryURL,
            localOpenListDataURL,
            localOpenListBackupsURL,
            kernelDirectoryURL,
            sitesDirectoryURL
        ]
        for dir in dirs {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
