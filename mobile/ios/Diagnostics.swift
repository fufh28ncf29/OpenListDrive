import Foundation
import UIKit
import Darwin

/// Persistent, auto-redacting diagnostic logger + automatic crash/signal/dirty-exit analyzer for iOS.
/// Designed specifically so users running via LiveContainer or iloader can export complete crash & runtime logs in 1 tap.
final class MobileDiagnostics: @unchecked Sendable {
    static let shared = MobileDiagnostics()

    private let queue = DispatchQueue(label: "io.openlistdrive.mobile.diag", qos: .utility)
    private let logsDir: URL
    private let logFileURL: URL
    private let sessionMarkerURL: URL
    private var ringLines: [String] = []
    private(set) var detectedPreviousCrashReport: String?

    private static var staticCrashDirPath: UnsafeMutablePointer<CChar>?

    private init() {
        let appSupport = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("OpenListDrive/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.logsDir = dir
        self.logFileURL = dir.appendingPathComponent("openlistdrive-ios.log")
        self.sessionMarkerURL = dir.appendingPathComponent("session.active")
        Self.staticCrashDirPath = strdup(dir.path)
    }

    func installHandlersAndCheckPreviousSession() {
        // 1. Check if previous launch died unexpectedly (crash, OOM jetsam, or LiveContainer/Go signal kill!)
        if FileManager.default.fileExists(atPath: sessionMarkerURL.path) {
            let prevMarker = (try? String(contentsOf: sessionMarkerURL, encoding: .utf8)) ?? ""
            let recentTail = readLogTail(maxLines: 80)
            let stamp = Self.fileTimestamp()
            let analysisURL = logsDir.appendingPathComponent("crash-analysis-\(stamp).log")
            let isLC = Self.isLikelyLiveContainer()
            let report = """
            === OpenList Drive iOS 自动异常退出分析报告 ===
            生成时间: \(ISO8601DateFormatter().string(from: Date()))
            上次会话信息: \(prevMarker.trimmingCharacters(in: .whitespacesAndNewlines))
            运行环境: \(Self.environmentSummary())
            疑似原因分析:
            - 上一次会话未正常进入后台或退出（可能发生未捕获异常、系统低内存回收 OOM、或 \(isLC ? "LiveContainer 宿主与 Go 运行时信号冲突" : "本机 OpenList 核心异常终止")）。
            - 建议：若在 LiveContainer 中运行，优先使用「远程 OpenList 站点」或检查下方最近日志。

            --- 上次异常前最近 80 条运行日志 ---
            \(recentTail)
            """
            try? Self.redact(report).write(to: analysisURL, atomically: true, encoding: .utf8)
            detectedPreviousCrashReport = analysisURL.lastPathComponent
        }

        // Write active session marker
        let marker = "Started \(ISO8601DateFormatter().string(from: Date())) | \(Self.environmentSummary())"
        try? marker.write(to: sessionMarkerURL, atomically: true, encoding: .utf8)

        // 2. Skip overriding LiveContainer's own exception/signal hooks (prevents instant crash on guest launch!)
        if !Self.isLikelyLiveContainer() {
            NSSetUncaughtExceptionHandler { exception in
                let text = """
                === Uncaught NSException ===
                Time: \(ISO8601DateFormatter().string(from: Date()))
                Name: \(exception.name.rawValue)
                Reason: \(exception.reason ?? "unknown")
                Stack:
                \(exception.callStackSymbols.joined(separator: "\n"))
                """
                MobileDiagnostics.writeEmergencyCrash(text)
            }

            let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE]
            for sig in signals {
                signal(sig) { s in
                    let msg = "=== Fatal POSIX Signal \(s) ===\nNote: Caught fatal signal during execution.\n"
                    if let dirPtr = MobileDiagnostics.staticCrashDirPath {
                        let path = String(cString: dirPtr) + "/crash-signal-\(s).log"
                        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
                        if fd >= 0 {
                            msg.withCString { ptr in _ = write(fd, ptr, strlen(ptr)) }
                            close(fd)
                        }
                    }
                    signal(s, SIG_DFL)
                    raise(s)
                }
            }
        } else {
            info("Lifecycle", "LiveContainer host detected; preserving host exception & signal handlers")
        }

        info("Lifecycle", "App launched | \(Self.environmentSummary())")
    }

    func markCleanBackground() {
        try? FileManager.default.removeItem(at: sessionMarkerURL)
        info("Lifecycle", "Entered background cleanly (session marker cleared)")
    }

    func markForegroundActive() {
        let marker = "Active \(ISO8601DateFormatter().string(from: Date())) | \(Self.environmentSummary())"
        try? marker.write(to: sessionMarkerURL, atomically: true, encoding: .utf8)
    }

    private static func writeEmergencyCrash(_ text: String) {
        guard let dirPtr = staticCrashDirPath else { return }
        let path = String(cString: dirPtr) + "/crash-exception-\(fileTimestamp()).log"
        try? redact(text).write(toFile: path, atomically: true, encoding: .utf8)
    }

    func info(_ tag: String, _ message: String) { append(level: "INFO", tag: tag, message: message) }
    func warn(_ tag: String, _ message: String) { append(level: "WARN", tag: tag, message: message) }
    func error(_ tag: String, _ message: String) { append(level: "ERROR", tag: tag, message: message) }

    private func append(level: String, tag: String, message: String) {
        // Condense noisy multi-line Go HTTP stack traces so exported diagnostic logs stay compact & readable
        let compactMsg: String
        if tag == "OpenListCore", message.count > 260, message.contains("\n") {
            compactMsg = String(message.split(separator: "\n", maxSplits: 1).first ?? "") + " [stack truncated]"
        } else {
            compactMsg = message
        }
        let safe = Self.redact(compactMsg)
        let ts = Self.logTimestamp()
        let line = "\(ts) [\(level)] [\(tag)] \(safe)"
        queue.async {
            self.ringLines.append(line)
            if self.ringLines.count > 1200 { self.ringLines.removeFirst(self.ringLines.count - 1200) }
            // Roll log file if > 2 MB
            if let attrs = try? FileManager.default.attributesOfItem(atPath: self.logFileURL.path),
               let sz = attrs[.size] as? Int64, sz > 2 * 1024 * 1024 {
                let backup = self.logsDir.appendingPathComponent("openlistdrive-ios.prev.log")
                try? FileManager.default.removeItem(at: backup)
                try? FileManager.default.moveItem(at: self.logFileURL, to: backup)
            }
            let payload = Data((line + "\n").utf8)
            if FileManager.default.fileExists(atPath: self.logFileURL.path),
               let fh = try? FileHandle(forWritingTo: self.logFileURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: payload)
            } else {
                try? payload.write(to: self.logFileURL, options: .atomic)
            }
        }
    }

    func recentLines(limit: Int = 200) -> [String] {
        queue.sync {
            if !ringLines.isEmpty { return Array(ringLines.suffix(limit)) }
            return readLogTail(maxLines: limit).components(separatedBy: "\n").filter { !$0.isEmpty }
        }
    }

    func listCrashReports() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: logsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("crash-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func clearCrashReports() {
        for f in listCrashReports() { try? FileManager.default.removeItem(at: f) }
        detectedPreviousCrashReport = nil
    }

    /// Compiles a complete, secret-redacted diagnostic report file ready for UIActivityViewController export.
    func buildExportableReportURL(extraContext: String = "") -> URL {
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("OpenListDriveDiagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let outURL = outDir.appendingPathComponent("OpenListDrive-iOS-Diagnostics-\(Self.fileTimestamp()).txt")

        var sections: [String] = []
        sections.append("""
        ========================================================
        OpenList Drive iOS 诊断与错误分析日志包（敏感凭据已自动脱敏）
        ========================================================
        导出时间: \(ISO8601DateFormatter().string(from: Date()))
        运行环境: \(Self.environmentSummary())
        当前内存占用: \(formatByteCount(Self.currentResidentMemoryBytes()))
        LiveContainer 宿主检测: \(Self.isLikelyLiveContainer() ? "是（检测到来宾容器环境）" : "否（独立签名/原生安装）")
        \(extraContext.isEmpty ? "" : "\n--- 当前应用状态 ---\n\(extraContext)")
        """)

        let crashes = listCrashReports()
        if !crashes.isEmpty {
            var crashText = "\n================ 崩溃与异常分析报告 (\(crashes.count) 份) ================\n"
            for url in crashes.prefix(6) {
                crashText += "\n>>> 文件: \(url.lastPathComponent)\n"
                crashText += (try? String(contentsOf: url, encoding: .utf8)) ?? "(读取失败)"
                crashText += "\n"
            }
            sections.append(crashText)
        } else {
            sections.append("\n================ 崩溃记录 ================\n暂无历史闪退/崩溃报告。\n")
        }

        let liveLog = readLogTail(maxLines: 800)
        sections.append("\n================ 最近运行与 OpenList 核心日志 ================\n\(liveLog)\n")

        let finalPayload = Self.redact(sections.joined(separator: "\n"))
        try? finalPayload.write(to: outURL, atomically: true, encoding: .utf8)
        info("Diagnostics", "Exported diagnostic report: \(outURL.lastPathComponent)")
        return outURL
    }

    private func readLogTail(maxLines: Int) -> String {
        guard let text = try? String(contentsOf: logFileURL, encoding: .utf8) else { return "" }
        let lines = text.components(separatedBy: "\n")
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    static func isLikelyLiveContainer() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["LC_HOME_PATH"] != nil || env["LIVECONTAINER_DATA_UUID"] != nil { return true }
        let path = Bundle.main.bundlePath.lowercased()
        return path.contains("livecontainer") || path.contains("applications/")
    }

    static func currentResidentMemoryBytes() -> Int64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kerr == KERN_SUCCESS ? Int64(info.resident_size) : 0
    }

    static func environmentSummary() -> String {
        var sys = utsname()
        uname(&sys)
        let machine = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let ver = ProcessInfo.processInfo.operatingSystemVersionString
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "Model=\(machine) | OS=\(ver) | App=\(appVer)(\(build)) | BundleID=\(Bundle.main.bundleIdentifier ?? "unknown")"
    }

    static func redact(_ text: String) -> String {
        var out = text
        let patterns = [
            (#"(?i)(authorization\s*[:=]\s*)(?:bearer\s+)?[A-Za-z0-9._\-]+"#, "$1[REDACTED]"),
            (#"(?i)(token["']?\s*[:=]\s*["']?)[A-Za-z0-9._\-]{8,}"#, "$1[REDACTED]"),
            (#"(?i)(password["']?\s*[:=]\s*["']?)[^"'\s,&}]+"#, "$1[REDACTED]"),
            (#"(?i)(sign=)[^&\s\"']+"#, "$1[REDACTED]")
        ]
        for (pat, repl) in patterns {
            if let rx = try? NSRegularExpression(pattern: pat) {
                out = rx.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: repl)
            }
        }
        return out
    }

    private static func logTimestamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f.string(from: Date())
    }

    private static func fileTimestamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }
}
