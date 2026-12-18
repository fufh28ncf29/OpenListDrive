import Foundation
#if !LITE_CLIENT
import Openlistlib
#endif
import Darwin

/// OpenList runtime controller:
/// - FULL build: Embedded OpenList Go runtime (initialized on-demand ONLY when user selects Local OpenList).
/// - LITE_CLIENT build: Pure Swift remote client with ZERO Go runtime (100% LiveContainer compatible!).
#if !LITE_CLIENT
final class Server: NSObject, OpenlistlibEventProtocol, OpenlistlibLogCallbackProtocol, @unchecked Sendable {
    static let shared = Server()
    static let isLiteBuild = false
    private let worker = DispatchQueue(label: "drive.core", qos: .userInitiated)
    private var ready = false

    func onStartError(_ t: String?, err: String?) {
        MobileDiagnostics.shared.error("OpenListCore", "StartError(\(t ?? "-")): \(err ?? "unknown")")
    }
    func onShutdown(_ t: String?) {
        MobileDiagnostics.shared.info("OpenListCore", "Shutdown(\(t ?? "-"))")
    }
    func onProcessExit(_ code: Int) {
        MobileDiagnostics.shared.warn("OpenListCore", "ProcessExit(code=\(code))")
    }
    func onLog(_ level: Int16, time: Int64, message: String?) {
        guard let msg = message, !msg.isEmpty else { return }
        if level >= 4 { MobileDiagnostics.shared.error("OpenListCore", msg) }
        else if level == 3 { MobileDiagnostics.shared.warn("OpenListCore", msg) }
        else { MobileDiagnostics.shared.info("OpenListCore", msg) }
    }

    func flush() {
        worker.async {
            if self.ready {
                var e: NSError?
                OpenlistlibForceDBSync(&e)
                if let e { MobileDiagnostics.shared.warn("OpenListCore", "ForceDBSync warning: \(e.localizedDescription)") }
            }
        }
    }

    func connectLocal() async throws -> Drive {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do {
                    var e: NSError?
                    if !self.ready {
                        setenv("GODEBUG", "asyncpreemptoff=1", 1)
                        MobileDiagnostics.shared.info("OpenListCore", "Initializing embedded OpenList v4.2.10 (GODEBUG=asyncpreemptoff=1)")

                        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                            .appendingPathComponent("OpenList", isDirectory: true)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        var privateDir = dir
                        var values = URLResourceValues()
                        values.isExcludedFromBackup = true
                        try privateDir.setResourceValues(values)

                        OpenlistlibSetConfigData(dir.path)
                        OpenlistlibSetConfigLogStd(false)
                        OpenlistlibInit(self, self, &e)
                        if let e {
                            MobileDiagnostics.shared.error("OpenListCore", "OpenlistlibInit failed: \(e.localizedDescription)")
                            throw e
                        }
                        self.ready = true
                    }

                    if !OpenlistlibIsRunning("") {
                        MobileDiagnostics.shared.info("OpenListCore", "Starting local HTTP server...")
                        OpenlistlibStartWithOptions(#"{"mode":"local"}"#, &e)
                        if let e {
                            MobileDiagnostics.shared.error("OpenListCore", "StartWithOptions failed: \(e.localizedDescription)")
                            throw e
                        }
                    }

                    var boundURL: URL?
                    var lastStatus = ""
                    for attempt in 0..<40 {
                        let status: String? = OpenlistlibRuntimeStatus()
                        lastStatus = status ?? ""
                        if let data = status?.data(using: .utf8),
                           let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           info["address"] as? String == "127.0.0.1",
                           (info["endpoints"] as? [String: Bool])?["http"] == true,
                           let port = info["http_port"] as? Int, (1...65535).contains(port),
                           let url = URL(string: "http://127.0.0.1:\(port)") {
                            boundURL = url
                            MobileDiagnostics.shared.info("OpenListCore", "Local OpenList ready at \(url.absoluteString) (attempt \(attempt + 1))")
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.1)
                    }

                    guard let url = boundURL else {
                        MobileDiagnostics.shared.error("OpenListCore", "Local server timed out. Last status: \(lastStatus)")
                        throw DriveError("本机 OpenList 启动超时未就绪（可在下方导出诊断日志，或切换远程 OpenList 站点）。")
                    }

                    let token: String? = OpenlistlibAdminToken(&e)
                    if let e {
                        MobileDiagnostics.shared.error("OpenListCore", "AdminToken error: \(e.localizedDescription)")
                        throw e
                    }
                    guard let token, !token.isEmpty else {
                        throw DriveError("本机管理会话创建失败")
                    }
                    continuation.resume(returning: Drive(base: url, token: token, siteID: SiteConfig.localDefault.id, siteName: SiteConfig.localDefault.name, isLocal: true))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func connectSite(_ site: SiteConfig) async throws -> (drive: Drive, updatedToken: String?) {
        if site.isLocal {
            let d = try await connectLocal()
            return (d, nil)
        }
        return try await Self.connectRemote(site)
    }

    static func connectRemote(_ site: SiteConfig) async throws -> (drive: Drive, updatedToken: String?) {
        guard let url = URL(string: site.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw DriveError("远程 OpenList 地址格式无效（需以 http:// 或 https:// 开头）")
        }
        MobileDiagnostics.shared.info("RemoteSite", "Connecting remote site '\(site.name)' at \(url.host ?? "unknown")")
        var tok = site.token
        if tok.isEmpty && !site.username.isEmpty && !site.password.isEmpty {
            tok = try await Drive.loginRemote(base: url, username: site.username, password: site.password)
        }
        let drive = Drive(base: url, token: tok, siteID: site.id, siteName: site.name, isLocal: false)
        do {
            _ = try await drive.list("/", page: 1, refresh: false)
            return (drive, tok != site.token ? tok : nil)
        } catch {
            if !site.username.isEmpty && !site.password.isEmpty {
                let fresh = try await Drive.loginRemote(base: url, username: site.username, password: site.password)
                let retryDrive = Drive(base: url, token: fresh, siteID: site.id, siteName: site.name, isLocal: false)
                _ = try await retryDrive.list("/", page: 1, refresh: false)
                return (retryDrive, fresh)
            }
            MobileDiagnostics.shared.error("RemoteSite", "Failed connecting '\(site.name)': \(error.localizedDescription)")
            throw error
        }
    }
}
#else
/// Pure Swift Lite Client for LiveContainer (ZERO Go runtime / ZERO c-archive constructors!).
final class Server: @unchecked Sendable {
    static let shared = Server()
    static let isLiteBuild = true

    func flush() {}

    func connectLocal() async throws -> Drive {
        throw DriveError("当前为 LiveContainer 轻量兼容版（不含本机 Go 内核）。请点击下方「连接远程 OpenList 站点」接入群晖 NAS / macOS / VPS 上的 OpenList 服务。")
    }

    func connectSite(_ site: SiteConfig) async throws -> (drive: Drive, updatedToken: String?) {
        if site.isLocal {
            throw DriveError("当前为 LiveContainer 轻量兼容版（不含本机 Go 内核）。请点击下方「连接远程 OpenList 站点」接入群晖 NAS / macOS / VPS 上的 OpenList 服务。")
        }
        guard let url = URL(string: site.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw DriveError("远程 OpenList 地址格式无效（需以 http:// 或 https:// 开头）")
        }
        MobileDiagnostics.shared.info("RemoteSite", "Connecting remote site '\(site.name)' at \(url.host ?? "unknown") (Lite Client)")
        var tok = site.token
        if tok.isEmpty && !site.username.isEmpty && !site.password.isEmpty {
            tok = try await Drive.loginRemote(base: url, username: site.username, password: site.password)
        }
        let drive = Drive(base: url, token: tok, siteID: site.id, siteName: site.name, isLocal: false)
        do {
            _ = try await drive.list("/", page: 1, refresh: false)
            return (drive, tok != site.token ? tok : nil)
        } catch {
            if !site.username.isEmpty && !site.password.isEmpty {
                let fresh = try await Drive.loginRemote(base: url, username: site.username, password: site.password)
                let retryDrive = Drive(base: url, token: fresh, siteID: site.id, siteName: site.name, isLocal: false)
                _ = try await retryDrive.list("/", page: 1, refresh: false)
                return (retryDrive, fresh)
            }
            MobileDiagnostics.shared.error("RemoteSite", "Failed connecting '\(site.name)': \(error.localizedDescription)")
            throw error
        }
    }
}
#endif
