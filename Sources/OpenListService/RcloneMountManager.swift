import Darwin
import Foundation
import OpenListCore

public struct RcloneHardwareProfile: Sendable, Hashable {
    public let totalRAMBytes: UInt64
    public let cacheDriveFreeBytes: UInt64
    public let cpuCount: Int

    public init(totalRAMBytes: UInt64, cacheDriveFreeBytes: UInt64, cpuCount: Int) {
        self.totalRAMBytes = totalRAMBytes
        self.cacheDriveFreeBytes = cacheDriveFreeBytes
        self.cpuCount = cpuCount
    }

    public static func detect(cacheDir: URL) -> RcloneHardwareProfile {
        let ram = max(UInt64(4) * 1024 * 1024 * 1024, ProcessInfo.processInfo.physicalMemory)
        let cpus = max(2, ProcessInfo.processInfo.activeProcessorCount)
        var freeDisk: UInt64 = UInt64(50) * 1024 * 1024 * 1024
        if let vals = try? cacheDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = vals.volumeAvailableCapacityForImportantUsage, important > 0 {
                freeDisk = UInt64(important)
            } else if let avail = vals.volumeAvailableCapacity, avail > 0 {
                freeDisk = UInt64(avail)
            }
        }
        return RcloneHardwareProfile(totalRAMBytes: ram, cacheDriveFreeBytes: freeDisk, cpuCount: cpus)
    }
}

public struct RcloneTunedPlan: Sendable, Hashable {
    public let preset: RcloneMountPreset
    public let engine: RcloneMacMountEngine
    public let vfsCacheMode: String
    public let vfsCacheMaxSizeMB: Int64
    public let vfsReadChunkSizeMB: Int
    public let vfsReadChunkSizeLimitMB: Int
    public let vfsReadAheadMB: Int
    public let bufferSizeMB: Int
    public let multiThreadStreams: Int
    public let multiThreadCutoffMB: Int
    public let transfers: Int
    public let dirCacheTime: String
    public let attrTimeout: String
    public let vfsWriteBack: String
    public let summaryLine: String
}

/// Hardware-aware auto-tuner for macOS `rclone nfsmount` / `rclone mount` (FUSE-T),
/// mirroring Windows `RcloneAutoTuner` so both desktop platforms share consistent performance tiers.
public enum RcloneAutoTuner {
    public static let remoteName = "openlist"

    public static func computePlan(
        preset: RcloneMountPreset,
        engine: RcloneMacMountEngine,
        hw: RcloneHardwareProfile
    ) -> RcloneTunedPlan {
        let ramGB = Double(hw.totalRAMBytes) / (1024.0 * 1024.0 * 1024.0)
        let freeDiskMB = Int64(hw.cacheDriveFreeBytes / (1024 * 1024))
        let safeDiskCapMB = max(Int64(2048), Int64(Double(freeDiskMB) * 0.20))

        let cacheMode: String
        let presetDiskCapMB: Int64
        let chunkMB: Int
        let chunkLimitMB: Int
        let readAheadMB: Int
        let bufferMB: Int
        let multiThreadStreams: Int
        let multiThreadCutoffMB: Int
        let transfers: Int
        let dirCacheTime: String

        switch preset {
        case .lightCache:
            cacheMode = "writes"
            presetDiskCapMB = 5120
            chunkMB = 16
            chunkLimitMB = 256
            readAheadMB = ramGB <= 8 ? 32 : (ramGB <= 16 ? 64 : 128)
            bufferMB = ramGB <= 8 ? 16 : 32
            multiThreadStreams = 2
            multiThreadCutoffMB = 128
            transfers = 2
            dirCacheTime = "24h"

        case .highThroughput:
            cacheMode = "full"
            presetDiskCapMB = 51200
            chunkMB = 32
            chunkLimitMB = 1024
            readAheadMB = ramGB <= 8 ? 128 : (ramGB <= 16 ? 256 : 512)
            bufferMB = ramGB <= 8 ? 32 : 64
            multiThreadStreams = (ramGB > 16 && hw.cpuCount >= 8) ? 6 : 4
            multiThreadCutoffMB = 32
            transfers = 6
            dirCacheTime = "72h"

        case .streaming:
            cacheMode = "full"
            presetDiskCapMB = 20480
            chunkMB = 16
            chunkLimitMB = 512
            readAheadMB = ramGB <= 8 ? 64 : (ramGB <= 16 ? 128 : 256)
            bufferMB = ramGB <= 8 ? 16 : (ramGB <= 16 ? 32 : 64)
            multiThreadStreams = ramGB <= 8 ? 2 : 4
            multiThreadCutoffMB = 64
            transfers = 4
            dirCacheTime = "72h"
        }

        let maxCacheMB = max(Int64(1024), min(presetDiskCapMB, safeDiskCapMB))
        let cacheGB = Double(maxCacheMB) / 1024.0
        let engineShort = engine == .nfsmount ? "NFS" : "FUSE-T"
        let summary = "\(engineShort) · \(preset.shortName) · cache=\(cacheMode)(\(String(format: "%.1f", cacheGB))G) · chunk=\(chunkMB)M→\(chunkLimitMB)M · ahead=\(readAheadMB)M · \(multiThreadStreams)线程"

        return RcloneTunedPlan(
            preset: preset,
            engine: engine,
            vfsCacheMode: cacheMode,
            vfsCacheMaxSizeMB: maxCacheMB,
            vfsReadChunkSizeMB: chunkMB,
            vfsReadChunkSizeLimitMB: chunkLimitMB,
            vfsReadAheadMB: readAheadMB,
            bufferSizeMB: bufferMB,
            multiThreadStreams: multiThreadStreams,
            multiThreadCutoffMB: multiThreadCutoffMB,
            transfers: transfers,
            dirCacheTime: dirCacheTime,
            attrTimeout: "30s",
            vfsWriteBack: "5s",
            summaryLine: summary
        )
    }

    public static func buildRemoteSpec(_ remoteRootPath: String) -> String {
        let norm = OpenListPath.normalize(remoteRootPath)
        if norm == "/" { return "\(remoteName):" }
        return "\(remoteName):\(norm.dropFirst())"
    }

    public static func sanitizeMountFolderName(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\\"<>|?*")
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: forbidden)
            .filter { !$0.isEmpty }
        let joined = parts.joined(separator: "-")
        let trimmed = String(joined.prefix(40)).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "OpenListDrive" : trimmed
    }

    /// Builds the macOS `rclone nfsmount` or `rclone mount` (FUSE-T) argument vector.
    /// Zero secrets are ever placed in argv — WebDAV and RC credentials are passed strictly via process environment variables.
    public static func buildMacMountArguments(
        remoteRootPath: String,
        mountPoint: String,
        volumeName: String,
        readOnly: Bool,
        plan: RcloneTunedPlan,
        cacheDir: String,
        logFilePath: String,
        rcPort: Int
    ) -> [String] {
        let subcommand = plan.engine == .nfsmount ? "nfsmount" : "mount"
        var args: [String] = [
            subcommand,
            buildRemoteSpec(remoteRootPath),
            mountPoint,
            "--config", "/dev/null",
            "--cache-dir", cacheDir,
            "--vfs-cache-mode", plan.vfsCacheMode,
            "--vfs-cache-max-size", "\(plan.vfsCacheMaxSizeMB)M",
            "--vfs-cache-max-age", "24h",
            "--vfs-cache-poll-interval", "1m",
            "--vfs-read-chunk-size", "\(plan.vfsReadChunkSizeMB)M",
            "--vfs-read-chunk-size-limit", "\(plan.vfsReadChunkSizeLimitMB)M",
            "--vfs-read-ahead", "\(plan.vfsReadAheadMB)M",
            "--buffer-size", "\(plan.bufferSizeMB)M",
            "--multi-thread-streams", "\(plan.multiThreadStreams)",
            "--multi-thread-cutoff", "\(plan.multiThreadCutoffMB)M",
            "--transfers", "\(plan.transfers)",
            "--dir-cache-time", plan.dirCacheTime,
            "--attr-timeout", plan.attrTimeout,
            "--vfs-write-back", plan.vfsWriteBack,
            "--vfs-read-wait", "10ms",
            "--no-modtime",
            "--rc",
            "--rc-addr", "127.0.0.1:\(rcPort)",
            "--log-level", "INFO",
            "--log-file", logFilePath
        ]

        if plan.engine == .fuseT {
            args.append(contentsOf: ["--volname", sanitizeMountFolderName(volumeName)])
        }

        if readOnly {
            args.append("--read-only")
        }

        return args
    }
}

public struct ActiveRcloneMacMount: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let siteID: UUID
    public let siteName: String
    public let remoteRootPath: String
    public let mountPoint: String
    public let plan: RcloneTunedPlan
    public let mountedAt: Date
    public let rcPort: Int
}

public struct RcloneMacLiveStats: Sendable, Hashable {
    public let speedBytesPerSec: Double
    public let totalBytes: Int64
    public let activeTransfers: Int
    public let vfsPendingUploads: Int
    public let errors: Int
}

/// Manages macOS `rclone nfsmount` (zero kext/macFUSE default) and optional `FUSE-T` mounts
/// with auto-tuned VFS parameters, env-only credentials, RC live stats/refresh, and clean unmount.
public actor RcloneMountManager {
    private struct RunningMount {
        let info: ActiveRcloneMacMount
        let process: Process
        let rcUser: String
        let rcPass: String
        let logFilePath: String
    }

    private var mounts: [UUID: RunningMount] = [:]

    public init() {}

    public static func locateRcloneBinary() -> String? {
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("Binaries/rclone").path)
            candidates.append(resURL.appendingPathComponent("rclone").path)
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Binaries/rclone").path)
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/rclone",
            "/usr/local/bin/rclone",
            "/usr/bin/rclone"
        ])

        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    public static func isFUSETAvailable() -> Bool {
        let fm = FileManager.default
        let markers = [
            "/usr/local/lib/libfuse-t.dylib",
            "/opt/homebrew/lib/libfuse-t.dylib",
            "/Library/Application Support/fuse-t"
        ]
        return markers.contains { fm.fileExists(atPath: $0) }
    }

    public static func detectVersion(executablePath: String? = nil) -> String? {
        guard let bin = executablePath ?? locateRcloneBinary() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["version"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        guard (try? proc.run()) != nil else { return nil }
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return out.split(separator: "\n").first.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    public func activeMounts() -> [ActiveRcloneMacMount] {
        // Prune exited processes
        for (id, entry) in mounts where !entry.process.isRunning {
            mounts.removeValue(forKey: id)
        }
        return mounts.values.map(\.info).sorted { $0.mountedAt < $1.mountedAt }
    }

    public func mount(
        site: SiteProfile,
        password: String,
        remoteRootPath: String = "/",
        preset: RcloneMountPreset = .streaming,
        engine: RcloneMacMountEngine = .nfsmount,
        readOnly: Bool = false,
        cacheBaseDir: URL,
        logsDir: URL
    ) async throws -> ActiveRcloneMacMount {
        guard let rcloneBin = Self.locateRcloneBinary() else {
            throw NSError(domain: "OpenListDrive.Rclone", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "未找到内置或系统 rclone 可执行文件。请重新安装包含 rclone 的安装包或执行 `brew install rclone`。"
            ])
        }
        guard let webDAVURL = site.webDAVEndpointURL else {
            throw NSError(domain: "OpenListDrive.Rclone", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "站点缺少有效的 WebDAV 端点地址"
            ])
        }

        let effectiveEngine: RcloneMacMountEngine = (engine == .fuseT && !Self.isFUSETAvailable()) ? .nfsmount : engine

        // Reuse existing active mount if same site & path
        if let existing = mounts.values.first(where: {
            $0.info.siteID == site.id
            && $0.info.remoteRootPath == OpenListPath.normalize(remoteRootPath)
            && $0.process.isRunning
        }) {
            return existing.info
        }

        let mountID = UUID()
        let fm = FileManager.default
        let mountRoot = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("OpenListDrive-Mounts", isDirectory: true)
        try fm.createDirectory(at: mountRoot, withIntermediateDirectories: true)

        let baseFolderName = RcloneAutoTuner.sanitizeMountFolderName(
            remoteRootPath == "/" ? site.name : "\(site.name)-\(OpenListPath.basename(of: remoteRootPath))"
        )
        var mountURL = mountRoot.appendingPathComponent(baseFolderName, isDirectory: true)
        if mounts.values.contains(where: { $0.info.mountPoint == mountURL.path }) {
            mountURL = mountRoot.appendingPathComponent("\(baseFolderName)-\(mountID.uuidString.prefix(4))", isDirectory: true)
        }
        try fm.createDirectory(at: mountURL, withIntermediateDirectories: true)

        let cacheDir = cacheBaseDir.appendingPathComponent("rclone-vfs/\(mountID.uuidString)", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)

        let logFile = logsDir.appendingPathComponent("rclone-mount-\(baseFolderName).log").path
        let hw = RcloneHardwareProfile.detect(cacheDir: cacheDir)
        let plan = RcloneAutoTuner.computePlan(preset: preset, engine: effectiveEngine, hw: hw)
        let rcPort = try Self.allocateLoopbackPort()
        let rcUser = "oldrive"
        let rcPass = Self.randomSecret()

        let obscuredPass = password.isEmpty ? "" : try await Self.obscurePassword(rcloneBin: rcloneBin, plainPassword: password)
        let args = RcloneAutoTuner.buildMacMountArguments(
            remoteRootPath: remoteRootPath,
            mountPoint: mountURL.path,
            volumeName: baseFolderName,
            readOnly: readOnly,
            plan: plan,
            cacheDir: cacheDir.path,
            logFilePath: logFile,
            rcPort: rcPort
        )

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: rcloneBin)
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["RCLONE_CONFIG_OPENLIST_TYPE"] = "webdav"
        env["RCLONE_CONFIG_OPENLIST_URL"] = webDAVURL.absoluteString
        env["RCLONE_CONFIG_OPENLIST_VENDOR"] = "other"
        if !site.username.isEmpty {
            env["RCLONE_CONFIG_OPENLIST_USER"] = site.username
        }
        if !obscuredPass.isEmpty {
            env["RCLONE_CONFIG_OPENLIST_PASS"] = obscuredPass
        }
        env["RCLONE_RC_USER"] = rcUser
        env["RCLONE_RC_PASS"] = rcPass
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        try proc.run()

        // Wait up to 12 seconds for mountPoint to show up in active OS mount table
        var mounted = false
        for _ in 0..<60 {
            if !proc.isRunning {
                let tail = Self.readLogTail(logFile)
                throw NSError(domain: "OpenListDrive.Rclone", code: Int(proc.terminationStatus), userInfo: [
                    NSLocalizedDescriptionKey: "rclone 挂载启动失败 (exit=\(proc.terminationStatus))\(tail.isEmpty ? "" : "：\(tail)")"
                ])
            }
            if Self.isPathMounted(mountURL.path) {
                mounted = true
                break
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        if !mounted {
            let tail = Self.readLogTail(logFile)
            proc.terminate()
            throw NSError(domain: "OpenListDrive.Rclone", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "rclone 挂载超时未就绪\(tail.isEmpty ? "" : "：\(tail)")"
            ])
        }

        let info = ActiveRcloneMacMount(
            id: mountID,
            siteID: site.id,
            siteName: site.name,
            remoteRootPath: OpenListPath.normalize(remoteRootPath),
            mountPoint: mountURL.path,
            plan: plan,
            mountedAt: Date(),
            rcPort: rcPort
        )
        mounts[mountID] = RunningMount(info: info, process: proc, rcUser: rcUser, rcPass: rcPass, logFilePath: logFile)
        DiagnosticLogger.shared.info("RcloneMount", "Mounted \(info.mountPoint) -> \(info.remoteRootPath) (\(plan.summaryLine))")
        return info
    }

    public func liveStats(for mountID: UUID) async -> RcloneMacLiveStats? {
        guard let entry = mounts[mountID], entry.process.isRunning else { return nil }
        guard let statsObj = await postRC(port: entry.info.rcPort, user: entry.rcUser, pass: entry.rcPass, endpoint: "/core/stats", body: [:]) else {
            return nil
        }
        let speed = statsObj["speed"] as? Double ?? 0
        let bytes = (statsObj["bytes"] as? NSNumber)?.int64Value ?? 0
        let transferring = (statsObj["transferring"] as? [Any])?.count ?? 0
        let errors = statsObj["errors"] as? Int ?? 0

        var pending = 0
        if let qObj = await postRC(port: entry.info.rcPort, user: entry.rcUser, pass: entry.rcPass, endpoint: "/vfs/queue", body: [:]),
           let qArr = qObj["queue"] as? [Any] {
            pending = qArr.count
        }
        return RcloneMacLiveStats(
            speedBytesPerSec: speed,
            totalBytes: bytes,
            activeTransfers: transferring,
            vfsPendingUploads: pending,
            errors: errors
        )
    }

    public func refreshRemoteParent(siteID: UUID, remotePath: String) async {
        let norm = OpenListPath.normalize(remotePath)
        let parent = OpenListPath.parent(of: norm)
        for entry in mounts.values where entry.info.siteID == siteID && entry.process.isRunning {
            let root = entry.info.remoteRootPath
            let relDir: String
            if root == "/" {
                relDir = String(parent.dropFirst())
            } else if parent == root {
                relDir = ""
            } else if parent.hasPrefix(root + "/") {
                relDir = String(parent.dropFirst(root.count + 1))
            } else {
                continue
            }
            _ = await postRC(
                port: entry.info.rcPort,
                user: entry.rcUser,
                pass: entry.rcPass,
                endpoint: "/vfs/refresh",
                body: ["dir": relDir, "_async": true]
            )
        }
    }

    public func unmount(mountID: UUID) async {
        guard let entry = mounts.removeValue(forKey: mountID) else { return }
        if entry.process.isRunning {
            _ = await postRC(port: entry.info.rcPort, user: entry.rcUser, pass: entry.rcPass, endpoint: "/core/quit", body: [:])
            for _ in 0..<20 where entry.process.isRunning {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        if Self.isPathMounted(entry.info.mountPoint) {
            try? await WebDAVMountManager.unmountVolume(at: entry.info.mountPoint)
        }
        if entry.process.isRunning {
            entry.process.terminate()
        }
        DiagnosticLogger.shared.info("RcloneMount", "Unmounted \(entry.info.mountPoint)")
    }

    public func unmountAll() async {
        let ids = Array(mounts.keys)
        for id in ids {
            await unmount(mountID: id)
        }
    }

    // MARK: - Helpers

    private func postRC(port: Int, user: String, pass: String, endpoint: String, body: [String: Any]) async -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(endpoint)") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        let creds = Data("\(user):\(pass)".utf8).base64EncodedString()
        req.setValue("Basic \(creds)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func obscurePassword(rcloneBin: String, plainPassword: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: rcloneBin)
                proc.arguments = ["obscure", "-"]
                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                    if let data = (plainPassword + "\n").data(using: .utf8) {
                        inPipe.fileHandleForWriting.write(data)
                    }
                    try? inPipe.fileHandleForWriting.close()
                    proc.waitUntilExit()
                    let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if proc.terminationStatus == 0 && !out.isEmpty {
                        cont.resume(returning: out)
                    } else {
                        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                        cont.resume(throwing: NSError(domain: "OpenListDrive.Rclone", code: Int(proc.terminationStatus), userInfo: [
                            NSLocalizedDescriptionKey: "rclone obscure 失败: \(err)"
                        ]))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func isPathMounted(_ mountPoint: String) -> Bool {
        let target = URL(fileURLWithPath: mountPoint).standardizedFileURL.path
        var st = statfs()
        if statfs(target, &st) == 0 {
            let mntOn = withUnsafePointer(to: &st.f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if URL(fileURLWithPath: mntOn).standardizedFileURL.path == target {
                return true
            }
        }
        return false
    }

    private static func allocateLoopbackPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "OpenListDrive.Rclone", code: -10, userInfo: [NSLocalizedDescriptionKey: "无法创建本地端口"])
        }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw NSError(domain: "OpenListDrive.Rclone", code: -11, userInfo: [NSLocalizedDescriptionKey: "无法分配 RC 监听端口"])
        }
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    private static func randomSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        for i in 0..<bytes.count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func readLogTail(_ path: String) -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.suffix(3).joined(separator: " | ")
    }
}
