import SwiftUI

// Only compiled into a disposable simulator app. Use the production Swift
// loader and DriveEngine interface. Never print token, HTTP body or config.
@main
struct BootProbe: App {
    @StateObject private var session = VLCSession()
    init() { MobileDiagnostics.shared.installHandlersAndCheckPreviousSession() }

    var body: some Scene {
        WindowGroup {
            VLCSurface(surface: session.surface).task {
                do {
                    let drive = try await Server.shared.connectLocal()
                    guard drive.base.host == "127.0.0.1", !drive.token.isEmpty else { return }
                    var request = URLRequest(url: drive.base.appendingPathComponent("api/me"))
                    request.setValue(drive.token, forHTTPHeaderField: "Authorization")
                    request.timeoutInterval = 10
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          json["code"] as? Int == 200,
                          let profile = json["data"] as? [String: Any],
                          profile["username"] as? String == "admin" else { return }
                    // Recreate the listener in-process, including the post-background
                    // recovery path, without re-initializing Go or the database.
                    let resumed = try await Server.shared.connectLocal(restart: true)
                    guard resumed.base.host == "127.0.0.1" else { return }
                    var verify = URLRequest(url: resumed.base.appendingPathComponent("api/me"))
                    verify.timeoutInterval = 10
                    verify.setValue(resumed.token, forHTTPHeaderField: "Authorization")
                    let (again, _) = try await URLSession.shared.data(for: verify)
                    guard let result = try JSONSerialization.jsonObject(with: again) as? [String: Any],
                          result["code"] as? Int == 200 else { return }
                    MobileDiagnostics.shared.phase("Loopback restart authenticated")
                    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("OpenList/data.db").path) else { return }
                    guard let media = Bundle.main.url(forResource:"sample",withExtension:"avi") else { return }
                    session.start(media)
                    defer { session.stop() }
                    for _ in 0..<100 {
                        try await Task.sleep(for: .milliseconds(150))
                        session.update()
                        if session.position > 0.3 { break }
                    }
                    guard session.position > 0.3 else { MobileDiagnostics.shared.phase("AVI playback failed"); return }
                    MobileDiagnostics.shared.phase("VLC AVI playback clock advanced")
                    try "ready".write(to: dir.appendingPathComponent("probe.ok"), atomically: true, encoding: .utf8)
                } catch {
                    MobileDiagnostics.shared.error("BootProbe", "startup or HTTP failure")
                }
            }
        }
    }
}
