import Foundation
import Openlistlib

// The framework owns all references to gomobile, including its callback protocols.
// A live Go runtime must remain loaded for the lifetime of the process.
public typealias DriveLog = @convention(c) (Int32, UnsafePointer<CChar>) -> Void

private final class Events: NSObject, OpenlistlibEventProtocol, OpenlistlibLogCallbackProtocol {
    let send: DriveLog
    init(_ send: @escaping DriveLog) { self.send = send }
    func onStartError(_ t: String?, err: String?) { send(4, err ?? "OpenList start failed") }
    func onShutdown(_ t: String?) { send(2, "OpenList stopped") }
    func onProcessExit(_ code: Int) { send(4, "OpenList exited \(code)") }
    func onLog(_ level: Int16, time: Int64, message: String?) {
        if let message, !message.isEmpty { send(Int32(level), message) }
    }
}

// Calls are serialized by Server.worker. Returned C strings are owned by the caller.
private var events: Events?
@_cdecl("OLDCoreCommandV1")
public func driveCoreCommand(_ command: Int32, _ argument: UnsafePointer<CChar>, _ log: @escaping DriveLog) -> UnsafeMutablePointer<CChar>? {
    var error: NSError?
    var result: String?
    switch command {
    case 0:
        if events == nil {
            let listener = Events(log)
            OpenlistlibSetConfigData(String(cString: argument))
            OpenlistlibSetConfigLogStd(false)
            OpenlistlibInit(listener, listener, &error)
            if error == nil { events = listener }
        }
    case 1:
        if !OpenlistlibIsRunning("") {
            OpenlistlibStartWithOptions(#"{"mode":"local"}"#, &error)
        }
    case 2: result = OpenlistlibRuntimeStatus()
    case 3: result = OpenlistlibAdminToken(&error)
    case 4: OpenlistlibForceDBSync(&error)
    default: return strdup("!Unknown OpenList operation")
    }
    if let error { return strdup("!" + error.localizedDescription) }
    return strdup("+" + (result ?? ""))
}
