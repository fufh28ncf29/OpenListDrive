import Foundation
import Openlistlib

final class Server: NSObject, OpenlistlibEventProtocol, OpenlistlibLogCallbackProtocol, @unchecked Sendable {
    static let shared = Server()
    private let worker = DispatchQueue(label:"drive.core")
    private var ready = false
    func onStartError(_ t: String?, err: String?) {}
    func onShutdown(_ t: String?) {}
    func onProcessExit(_ code: Int) {}
    func onLog(_ level: Int16, time: Int64, message: String?) {}

    func flush() {
        worker.async {
            if self.ready { var e: NSError?; OpenlistlibForceDBSync(&e) }
        }
    }
    func connect() async throws -> Drive {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do {
                    var e: NSError?
                    if !self.ready {
                        let dir = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
                            .appendingPathComponent("OpenList",isDirectory:true)
                        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                        var privateDir = dir
                        var values = URLResourceValues()
                        values.isExcludedFromBackup = true
                        try privateDir.setResourceValues(values)
                        OpenlistlibSetConfigData(dir.path)
                        OpenlistlibSetConfigLogStd(false)
                        OpenlistlibInit(self,self,&e)
                        if let e { throw e }
                        self.ready = true
                    }
                    if !OpenlistlibIsRunning("") {
                        OpenlistlibStartWithOptions(#"{"mode":"local"}"#,&e)
                        if let e { throw e }
                    }
                    let status: String? = OpenlistlibRuntimeStatus()
                    guard let data = status?.data(using:.utf8),
                          let info = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                          info["address"] as? String == "127.0.0.1",
                          (info["endpoints"] as? [String:Bool])?["http"] == true,
                          let port = info["http_port"] as? Int, (1...65535).contains(port),
                          let url = URL(string:"http://127.0.0.1:\(port)") else {
                        throw DriveError("本机服务未就绪，请检查端口是否占用。")
                    }
                    let token: String? = OpenlistlibAdminToken(&e)
                    if let e { throw e }
                    guard let token, !token.isEmpty else { throw DriveError("本机管理会话创建失败") }
                    continuation.resume(returning:Drive(base:url,token:token))
                } catch { continuation.resume(throwing:error) }
            }
        }
    }
}
