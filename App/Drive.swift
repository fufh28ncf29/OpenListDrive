import WebKit

// One isolated WebKit session per local server process.
@MainActor final class Portal: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let origin: String
    let view: WKWebView
    @Published var issue = ""
    @Published var loading = false
    @Published var host = ""
    var section = 0
    var activeDownloads = [ObjectIdentifier:WKDownload]()
    init(origin:String) {
        self.origin = origin
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        view = WKWebView(frame:NSRect(x:0,y:0,width:1080,height:720),configuration:config)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
    }
    // The official frontend reads this session value before rendering its first route.
    func seedFirstSession(_ token:String) {
        guard let data = try? JSONEncoder().encode(token) else { return }
        let js = """
        if (location.origin === '\(origin)') {
            localStorage.setItem('token', \(String(decoding:data,as:UTF8.self)));
        }
        """
        view.configuration.userContentController.addUserScript(WKUserScript(source:js,injectionTime:.atDocumentStart,forMainFrameOnly:true))
    }
    func local(_ url:URL?) -> Bool {
        guard let url, let base = URL(string:origin) else { return false }
        return url.scheme == "http" && url.host == "127.0.0.1" && url.port == base.port && url.user == nil && url.password == nil
    }
    func visit(_ page:Int, path:String? = nil) {
        if page == section && path == nil && view.url != nil && issue.isEmpty { return }
        section = page
        issue = ""
        let route = path ?? (page == 4 ? "/@manage" : "/")
        guard let url = URL(string:origin + route), local(url) else { return }
        view.load(URLRequest(url:url))
    }
    func refresh() {
        issue = ""
        if view.url != nil { view.reload() } else { visit(section) }
    }
    func close() {
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.configuration.userContentController.removeAllUserScripts()
        for d in activeDownloads.values { d.cancel { _ in } }
        activeDownloads.removeAll()
    }
    func webView(_ webView:WKWebView, didStartProvisionalNavigation navigation:WKNavigation!) {
        loading = true
        issue = ""
    }
    func webView(_ webView:WKWebView, didCommit navigation:WKNavigation!) {
        host = local(webView.url) ? "" : webView.url?.host ?? ""
    }
    func webView(_ webView:WKWebView, didFinish navigation:WKNavigation!) {
        view.configuration.userContentController.removeAllUserScripts()
        loading = false
    }
    func failed(_ error:Error) {
        loading = false
        let e = error as NSError
        if e.code != NSURLErrorCancelled && !(e.domain == "WebKitErrorDomain" && e.code == 102) {
            issue = "页面加载失败，请检查服务状态后重试。"
        }
    }
    func webView(_ webView:WKWebView, didFail navigation:WKNavigation!,withError error:Error) { failed(error) }
    func webView(_ webView:WKWebView, didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView:WKWebView) {
        loading = false
        issue = "页面进程已停止，请重新载入。"
    }
    func webView(_ webView:WKWebView, decidePolicyFor action:WKNavigationAction,
                 decisionHandler:@escaping (WKNavigationActionPolicy)->Void) {
        guard let url = action.request.url,
              local(url) || ["https","blob","about","data"].contains(url.scheme ?? "") else {
            issue = "已阻止不支持的外部链接。"
            decisionHandler(.cancel)
            return
        }
        if action.shouldPerformDownload { decisionHandler(.download); return }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            webView.load(action.request)
            return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView:WKWebView, decidePolicyFor response:WKNavigationResponse,
                 decisionHandler:@escaping (WKNavigationResponsePolicy)->Void) {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField:"Content-Disposition") ?? ""
        decisionHandler(!response.canShowMIMEType || disposition.lowercased().contains("attachment") ? .download : .allow)
    }
    func webView(_ webView:WKWebView,navigationAction:WKNavigationAction,didBecome download:WKDownload) { track(download) }
    func webView(_ webView:WKWebView,navigationResponse:WKNavigationResponse,didBecome download:WKDownload) { track(download) }
    func track(_ download:WKDownload) {
        loading = false
        activeDownloads[ObjectIdentifier(download)] = download
        download.delegate = self
    }
    func download(_ download:WKDownload,decideDestinationUsing response:URLResponse,suggestedFilename:String,
                  completionHandler:@escaping (URL?)->Void) {
        let save = NSSavePanel()
        save.nameFieldStringValue = (suggestedFilename as NSString).lastPathComponent
        if save.runModal() == .OK, let url = save.url, !FileManager.default.fileExists(atPath:url.path) {
            completionHandler(url)
        } else {
            if let url = save.url, FileManager.default.fileExists(atPath:url.path) { issue = "目标文件已存在，请另存为新文件。" }
            activeDownloads.removeValue(forKey:ObjectIdentifier(download))
            completionHandler(nil)
        }
    }
    func downloadDidFinish(_ download:WKDownload) { activeDownloads.removeValue(forKey:ObjectIdentifier(download)) }
    func download(_ download:WKDownload,didFailWithError error:Error,resumeData:Data?) {
        activeDownloads.removeValue(forKey:ObjectIdentifier(download))
        issue = "下载未完成。"
    }
    func webView(_ webView:WKWebView,runOpenPanelWith parameters:WKOpenPanelParameters,
                 initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping ([URL]?)->Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        completionHandler(panel.runModal() == .OK ? panel.urls : nil)
    }
    func alert(_ message:String, _ frame:WKFrameInfo) -> NSAlert {
        let a = NSAlert()
        a.messageText = frame.securityOrigin.host
        a.informativeText = message
        a.addButton(withTitle:"确定")
        return a
    }
    func webView(_ webView:WKWebView,runJavaScriptAlertPanelWithMessage message:String,
                 initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping ()->Void) {
        alert(message,frame).runModal()
        completionHandler()
    }
    func webView(_ webView:WKWebView,runJavaScriptConfirmPanelWithMessage message:String,
                 initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping (Bool)->Void) {
        let a = alert(message,frame)
        a.addButton(withTitle:"取消")
        completionHandler(a.runModal() == .alertFirstButtonReturn)
    }
    func webView(_ webView:WKWebView,runJavaScriptTextInputPanelWithPrompt prompt:String,defaultText:String?,
                 initiatedByFrame frame:WKFrameInfo,completionHandler:@escaping (String?)->Void) {
        let a = alert(prompt,frame)
        let field = NSTextField(string:defaultText ?? "")
        field.frame.size = NSSize(width:300,height:24)
        a.accessoryView = field
        a.addButton(withTitle:"取消")
        completionHandler(a.runModal() == .alertFirstButtonReturn ? field.stringValue : nil)
    }
}

struct WebContent:NSViewRepresentable {
    let portal:Portal
    func makeNSView(context:Context) -> WKWebView { portal.view }
    func updateNSView(_ nsView:WKWebView,context:Context) {}
}

struct WorkspacePane:View {
    @ObservedObject var portal:Portal
    let page:Int
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:14) {
                Button { portal.view.goBack() } label: { Image(systemName:"chevron.left") }.help("后退")
                Button { portal.view.goForward() } label: { Image(systemName:"chevron.right") }.help("前进")
                Button { portal.refresh() } label: { Image(systemName:"arrow.clockwise") }.help("重新载入").keyboardShortcut("r")
                Divider().frame(height:16)
                if portal.host.isEmpty {
                    Text(page == 4 ? "管理后台" : "我的文件").font(.headline)
                } else {
                    Label(portal.host,systemImage:"globe").lineLimit(1)
                }
                if portal.loading { ProgressView().controlSize(.small) }
                Spacer()
                if page == 4 {
                    Button("存储管理") { portal.visit(4,path:"/@manage/storages") }
                    Button("添加存储") { portal.visit(4,path:"/@manage/storages/add") }
                }
                Button(page == 4 ? "后台首页" : "根目录") { portal.visit(page,path:page == 4 ? "/@manage" : "/") }
            }.padding(.horizontal,16).frame(height:44)
            Divider()
            if !portal.issue.isEmpty {
                HStack {
                    Text(portal.issue)
                    Spacer()
                    Button("重试") { portal.refresh() }
                }.padding(10).background(Color.orange.opacity(0.12))
            }
            WebContent(portal:portal)
        }.task(id:page) { portal.visit(page) }
    }
}

import FileProvider
import SwiftUI
import Darwin

enum ServiceError: String, LocalizedError {
    case missing = "安装包缺少 OpenList 内核，请使用完整的 macOS 安装包。"
    case port = "端口不可用，请换用 1024 到 65535 之间的空闲端口。"
    case setup = "无法初始化管理员，请检查数据目录，停机后可重置密码。"
    case startup = "服务未能启动，请检查配置文件和端口。"
    var errorDescription: String? { rawValue }
}

@MainActor final class LocalServer: ObservableObject {
    let home: URL
    let binary: URL
    @Published var port: String
    @Published var page:Int? = 0
    @Published var reset = false
    @Published var reveal = false
    @Published var busy = false
    @Published var portal: Portal?
    @Published var online = false
    @Published var events = [String]()
    @Published var problem = ""
    @Published var password = ""
    @Published var account = "admin"
    @Published var process: Process?
    var address: String { "http://127.0.0.1:" + port }
    var config: URL { home.appendingPathComponent("config.json") }
    var installed: Bool { FileManager.default.isExecutableFile(atPath: binary.path) }
    init(home: URL = URL.applicationSupportDirectory.appendingPathComponent("OpenListDrive/data"),
         binary: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/openlist")) {
        self.home = home
        self.binary = binary
        let json = (try? Data(contentsOf: home.appendingPathComponent("config.json"))).flatMap {
            try? JSONSerialization.jsonObject(with:$0) as? [String:Any]
        }
        port = String((json?["scheme"] as? [String:Any])?["http_port"] as? Int ?? 5244)
        note(installed ? "已检测到内置 OpenList 4.2.10" : ServiceError.missing.rawValue)
    }
    func showPortal(_ page:Int) {
        guard online, process?.isRunning == true else { return }
        if portal == nil { portal = Portal(origin:address) }
        self.page = page
        if portal?.section != page { portal?.visit(page) }
    }
    func note(_ message:String) {
        events.insert(Date().formatted(date:.omitted,time:.standard) + "    " + message, at:0)
        events = Array(events.prefix(100))
    }
    func prepare() throws -> Bool {
        guard installed else { throw ServiceError.missing }
        guard let n = Int(port), (1024...65535).contains(n) else { throw ServiceError.port }
        port = String(n)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServiceError.port }
        defer { close(fd) }
        var reuse:Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, 4)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(n).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let status = withUnsafePointer(to:&addr) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) {
                Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == 0 else { throw ServiceError.port }
        let fm = FileManager.default
        try fm.createDirectory(at:home,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let fresh = try fm.contentsOfDirectory(atPath:home.path).isEmpty
        var json = [String:Any]()
        if fm.fileExists(atPath:config.path) {
            guard let old = try JSONSerialization.jsonObject(with:Data(contentsOf:config)) as? [String:Any] else { throw ServiceError.setup }
            json = old
        }
        json["force"] = true
        json["scheme"] = ["address":"127.0.0.1","http_port":n,"https_port":-1] as [String:Any]
        for key in ["ftp","sftp","s3","log"] { json[key] = ["enable":false] }
        try JSONSerialization.data(withJSONObject:json,options:[.prettyPrinted,.sortedKeys]).write(to:config,options:.atomic)
        return fresh
    }
    func command(_ args:[String]) -> Process {
        let p = Process()
        p.executableURL = binary
        p.currentDirectoryURL = home
        p.arguments = args + ["--data",home.path,"--log-std"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        #if SMOKE
        let diagnostic = Pipe()
        p.standardError = diagnostic
        if args == ["server"] { p.standardOutput = diagnostic }
        diagnostic.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            for line in String(decoding:data,as:UTF8.self).components(separatedBy:"\n") {
                let msg = line.lowercased()
                if ["fatal","panic","failed","error","listening"].contains(where:msg.contains) &&
                    !["password","token","secret","http","sign="].contains(where:msg.contains) {
                    print("Core diagnostic:",line.prefix(180))
                }
            }
        }
        #endif
        return p
    }
    func initialize() async throws {
        let p = command(["admin","random"])
        let pipe = Pipe()
        p.standardOutput = pipe
        let output = try await Task.detached {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw ServiceError.setup }
            return String(decoding:data,as:UTF8.self).components(separatedBy:"\n")
        }.value
        #if SMOKE
        print("Admin response lines:",output.count,"password fields:",output.filter{$0.contains("password:")}.count)
        #endif
        guard let line = output.last(where:{$0.hasPrefix("password: ")}), line.count > 10 else { throw ServiceError.setup }
        account = String((output.last(where:{$0.hasPrefix("username: ")}) ?? "username: admin").dropFirst(10))
        reveal = false
        password = String(line.dropFirst(10))
        note("管理员密码已生成，请妥善保存")
    }
    func ready() async -> Bool {
        guard let child = process, child.isRunning else { return false }
        let request = URLRequest(url:URL(string:address + "/api/public/settings")!,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:2)
        guard let (data,response) = try? await URLSession.shared.data(for:request),
              response.url == request.url, let json = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              json["code"] as? Int == 200 else { return false }
        return child.isRunning && child === process
    }
    private func setupIfNeeded(fresh:Bool) async throws {
        let session = URLSession(configuration:.ephemeral,delegate:NoRedirect(),delegateQueue:nil)
        defer { session.finishTasksAndInvalidate() }
        let (status,_) = try await session.data(from:URL(string:address + "/api/public/init_status")!)
        guard let obj = try JSONSerialization.jsonObject(with:status) as? [String:Any],
              let result = obj["data"] as? [String:Any], let initialized = result["initialized"] as? Bool else { throw ServiceError.setup }
        if initialized {
            guard !fresh else { throw ServiceError.setup }
            return
        }
        let secret = UUID().uuidString.replacingOccurrences(of:"-",with:"")
        var req = URLRequest(url:URL(string:address + "/api/public/init/setup")!,timeoutInterval:8)
        req.httpMethod = "POST"
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject:["username":"admin","password":secret])
        let (data,_) = try await session.data(for:req)
        guard let response = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              response["code"] as? Int == 200 else { throw ServiceError.setup }
        account = "admin"
        reveal = false
        password = secret
        note("已创建本地管理员，请保存密码")
        // Only sign in automatically during the account creation that we just completed.
        req.url = URL(string:address + "/api/auth/login")
        if let (body,_) = try? await session.data(for:req),
           let login = try? JSONSerialization.jsonObject(with:body) as? [String:Any],
           let fields = login["data"] as? [String:Any], let token = fields["token"] as? String, !token.isEmpty {
            portal = Portal(origin:address)
            portal?.seedFirstSession(token)
        }
    }
    private func launch() async throws -> Process {
        let p = command(["server"])
        try p.run()
        process = p
        note("正在启动 " + address)
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds:350_000_000)
            if !p.isRunning { break }
            if await ready() { return p }
        }
        throw ServiceError.startup
    }
    func start(resetOnly:Bool = false) async {
        guard process == nil && !busy else { return }
        busy = true
        defer { busy = false }
        problem = ""
        do {
            let fresh = try prepare()
            if resetOnly && !fresh { try await initialize(); return }
            portal?.close()
            portal = nil
            let p = try await launch()
            try await setupIfNeeded(fresh:fresh)
            online = true
            note("服务已就绪 · PID " + String(p.processIdentifier))
        } catch {
            if let p = process, p.isRunning { p.terminate() }
            problem = error.localizedDescription
            note(problem)
            if process?.isRunning == false { process = nil }
        }
    }
    func stop(restart:Bool = false) async {
        guard !busy, let child = process else { return }
        busy = true
        online = false
        portal?.close()
        portal = nil
        if child.isRunning { child.terminate() }
        for _ in 0..<80 where child.isRunning { try? await Task.sleep(nanoseconds:100_000_000) }
        busy = false
        guard !child.isRunning else { problem = "仍在等待服务退出，请稍后重试。"; return }
        process = nil
        note("服务已停止")
        if restart { await start() }
    }
    func monitor() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds:4_000_000_000)
            guard !busy, let child = process else { continue }
            let ok = await ready()
            guard !busy, child === process else { continue }
            if online != ok { note(ok ? "服务已恢复" : "服务无响应") }
            online = ok
            if !child.isRunning { portal?.close(); portal = nil; process = nil; problem = "服务已退出，请检查配置后重启。" }
        }
    }
}

#if SMOKE
@main struct Smoke {
    @MainActor static func main() async throws {
        setbuf(stdout,nil)
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let server = LocalServer(home:home,binary:URL(fileURLWithPath:CommandLine.arguments[1]))
        defer {
            if server.process?.isRunning == true { server.process?.terminate() }
            try? FileManager.default.removeItem(at:home)
        }
        server.port = "15244"
        await server.start()
        guard server.online else { print(server.events); throw ServiceError.startup }
        print("PASS local API")
        guard let browser = server.portal else { throw ServiceError.setup }
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1100,height:720),styleMask:[.titled],backing:.buffered,defer:false)
        window.contentView = browser.view
        window.orderFrontRegardless()
        for (page,path,selector) in [(4,"/@manage/storages/add","button"),(4,"/@manage/settings/site","input"),(5,"/","body"),(4,"/@manage/storages","button")] {
            browser.visit(page,path:path)
            var passed = false
            for _ in 0..<50 {
                try await Task.sleep(nanoseconds:300_000_000)
                guard !browser.view.isLoading, browser.view.url?.path == path else { continue }
                let check = "!!localStorage.getItem('token') && document.body.innerText.length > 10 && !!document.querySelector('\(selector)')"
                if (try? await browser.view.evaluateJavaScript(check)) as? Bool == true { passed = true; break }
            }
            guard passed else {
                print("WebKit route failed",path,browser.issue,"login redirect:",browser.view.url?.path == "/@login")
                throw ServiceError.setup
            }
            print("PASS WebKit",path)
        }
        window.orderOut(nil)
        window.contentView = nil
        let second = LocalServer(home:home,binary:server.binary)
        await second.start()
        guard second.problem == ServiceError.port.rawValue else { throw ServiceError.port }
        print("PASS occupied port")
        for i in 1...2 {
            var req = URLRequest(url:URL(string:server.address + "/api/auth/login")!)
            req.httpMethod = "POST"
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject:["username":server.account,"password":server.password])
            let (data,_) = try await URLSession.shared.data(for:req)
            let obj = try JSONSerialization.jsonObject(with:data) as? [String:Any]
            guard obj?["code"] as? Int == 200 else { throw ServiceError.setup }
            print("PASS admin login",i)
            if i == 1 {
                await server.stop(restart:true)
                guard server.online else { throw ServiceError.startup }
            }
        }
        await server.stop()
        guard server.process == nil else { throw ServiceError.startup }
        print("PASS restart and stop")
        let old = server.password
        await server.start(resetOnly:true)
        guard server.password != old else { throw ServiceError.setup }
        print("PASS password reset")
    }
}
#else
@MainActor final class Lifecycle: NSObject, NSApplicationDelegate {
    weak var service: LocalServer?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification:Notification) {
        if let p = service?.process, p.isRunning { p.terminate() }
    }
}
@main struct Drive: App {
    @NSApplicationDelegateAdaptor(Lifecycle.self) var lifecycle
    @StateObject var server = LocalServer()
    @Environment(\.openWindow) var openWindow
    var body: some Scene {
        Window("OpenList Drive",id:"main") {
            Console(server:server)
                .onAppear { lifecycle.service = server }
        }.defaultSize(width:1180,height:760)
        MenuBarExtra("OpenList Drive",systemImage:server.online ? "externaldrive.fill.badge.checkmark" : "externaldrive") {
            Text(server.online ? server.address : "OpenList · " + server.state)
            Button("显示控制中心") { server.page = 0; openWindow(id:"main"); NSApp.activate(ignoringOtherApps:true) }
            Divider()
            Button("管理后台") { server.showPortal(4); openWindow(id:"main"); NSApp.activate(ignoringOtherApps:true) }.disabled(!server.online)
            Button("我的文件") { server.showPortal(5); openWindow(id:"main"); NSApp.activate(ignoringOtherApps:true) }.disabled(!server.online)
            Button("在 Finder 中连接") { server.finder() }.disabled(!server.online)
            Controls(server:server)
            Divider()
            Button("退出并停止服务") { NSApp.terminate(nil) }.disabled(server.busy)
        }
    }
}

extension LocalServer {
    var state:String { busy ? "处理中" : online ? "运行中" : process == nil ? "已停止" : "等待响应" }
    func finder() {
        guard online, let url = URL(string:"dav://127.0.0.1:" + port + "/dav/") else { return }
        if !NSWorkspace.shared.open(url) { problem = "请在 Finder 按 ⌘K，输入 " + address + "/dav/" }
    }
}

struct Controls:View {
    @ObservedObject var server:LocalServer
    var body:some View {
        Group {
            if server.process == nil {
                Button { Task { await server.start() } } label: { Label("启动服务",systemImage:"play.fill") }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("重启服务") { Task { await server.stop(restart:true) } }
                Button("停止服务") { Task { await server.stop() } }
            }
        }.disabled(server.busy)
    }
}

struct Console: View {
    @ObservedObject var server:LocalServer
    var body:some View {
        NavigationSplitView {
            List(selection:$server.page) {
                Section("这台 Mac") {
                    Label("本地服务",systemImage:"server.rack").tag(0)
                    Label("管理后台",systemImage:"switch.2").tag(4)
                    Label("我的文件",systemImage:"folder").tag(5)
                    Label("配置与备份",systemImage:"slider.horizontal.3").tag(1)
                    Label("运行记录",systemImage:"clock.arrow.circlepath").tag(2)
                }
                Section("其他服务器") { Label("远程连接",systemImage:"network").tag(3) }
            }.listStyle(.sidebar)
            .safeAreaInset(edge:.bottom) {
                HStack { Circle().fill(server.online ? Color.green : .secondary).frame(width:8,height:8)
                    Text("本地服务 · " + server.state).font(.callout); Spacer()
                }.padding()
            }.navigationSplitViewColumnWidth(min:165,ideal:184)
        } detail: {
            if let page = server.page, page == 4 || page == 5 {
                Group {
                    if server.online, let portal = server.portal {
                        WorkspacePane(portal:portal,page:page)
                    } else if server.online {
                        ProgressView().task { server.showPortal(page) }
                    } else {
                        ContentUnavailableView {
                            Label("本地服务" + server.state,systemImage:"server.rack")
                        } description: {
                            Text(server.problem.isEmpty ? "启动本机 OpenList 后即可在这里操作。" : server.problem)
                        } actions: {
                            Controls(server:server)
                            Button("返回本地服务") { server.page = 0 }
                        }
                    }
                }.navigationTitle(page == 4 ? "管理后台" : "我的文件")
            } else if server.page == 3 { Connection().navigationTitle("远程连接") }
            else {
                ScrollView {
                    VStack(alignment:.leading,spacing:20) {
                        if let n = server.page, n == 2 { records }
                        else if server.page == 1 { settings }
                        else { overview }
                        if !server.problem.isEmpty {
                            Label(server.problem,systemImage:"exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
                        }
                        if !server.password.isEmpty { credentials }
                    }.frame(maxWidth:760,alignment:.leading).padding(28)
                }.navigationTitle(server.page == 1 ? "配置与备份" : server.page == 2 ? "运行记录" : "本地服务")
            }
        }.frame(minWidth:940,minHeight:590)
        .task { await server.monitor() }
        .confirmationDialog("重置管理员密码？旧密码将失效。",isPresented:$server.reset,titleVisibility:.visible) {
            Button("重置密码",role:.destructive) { Task { await server.start(resetOnly:true) } }
        }
    }
    var overview:some View {
        VStack(alignment:.leading,spacing:20) {
            HStack(spacing:16) {
                Image(systemName:"server.rack").font(.system(size:30,weight:.medium)).foregroundStyle(.white)
                    .frame(width:62,height:62).background(.blue.gradient,in:RoundedRectangle(cornerRadius:15))
                VStack(alignment:.leading,spacing:5) {
                    Text("OpenList").font(.title.bold())
                    Text("本机服务端   ·   v4.2.10").foregroundStyle(.secondary)
                }
                Spacer()
                if server.busy { ProgressView().controlSize(.small) }
                Text(server.state).font(.headline).foregroundStyle(server.online ? Color.green : .secondary)
            }
            GroupBox {
                VStack(spacing:15) {
                    LabeledContent("服务地址") { Text(server.address).monospaced().textSelection(.enabled) }
                    Divider()
                    LabeledContent("访问范围",value:"仅此 Mac")
                    if let p = server.process { LabeledContent("进程 ID",value:String(p.processIdentifier)) }
                    Divider()
                    HStack {
                        Controls(server:server)
                        Spacer()
                        Button("打开管理后台") { server.showPortal(4) }.disabled(!server.online)
                    }.controlSize(.large)
                }.padding(12)
            }
            if server.password.isEmpty && !FileManager.default.fileExists(atPath:server.config.path) {
                Label("首次启动将自动创建管理员账号。登录后台后，在「存储」中添加网盘。",systemImage:"info.circle").foregroundStyle(.secondary)
            }
            HStack {
                Button { server.showPortal(5) } label: { Label("浏览文件",systemImage:"folder") }
                Button { server.finder() } label: { Label("Finder 连接 WebDAV",systemImage:"externaldrive.connected.to.line.below") }
                Spacer()
                Button("复制 WebDAV 地址") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(server.address + "/dav/",forType:.string)
                }
            }.disabled(!server.online)
            Divider()
            Text("关闭窗口后服务仍在菜单栏运行。退出 OpenList Drive 将停止本地服务。").font(.callout).foregroundStyle(.secondary)
        }
    }
    var credentials:some View {
        GroupBox {
            VStack(alignment:.leading,spacing:10) {
                Label("管理员 · " + server.account,systemImage:"key.fill").font(.headline)
                HStack {
                    Text(server.reveal ? server.password : "••••••••").monospaced().textSelection(.enabled)
                    Button(server.reveal ? "隐藏" : "显示密码") { server.reveal.toggle() }
                    Spacer()
                    Button("已保存，清除显示") { server.password = ""; server.reveal = false }
                }
                Text("密码仅本次可见，请保存并在后台修改。").foregroundStyle(.secondary)
            }.padding(10)
        }
    }
    var settings:some View {
        VStack(alignment:.leading,spacing:16) {
            Text("服务配置").font(.title2.bold())
            LabeledContent("本机 HTTP 端口") { TextField("5244",text:$server.port).frame(width:100) }
                .disabled(server.process != nil || server.busy)
            Text("停机后可修改端口，下次启动时生效。").foregroundStyle(.secondary)
            Divider()
            Text("数据目录").font(.headline)
            Text(server.home.path).textSelection(.enabled).foregroundStyle(.secondary)
            Button("打开数据目录") { NSWorkspace.shared.open(server.home) }
                .disabled(!FileManager.default.fileExists(atPath:server.home.path))
            HStack {
                Button("备份数据目录…") { saveBackup() }
                    .disabled(!FileManager.default.fileExists(atPath:server.config.path))
                Button("重置管理员密码…") { server.reset = true }
            }.disabled(server.process != nil || server.busy)
            Text("请先停止服务。备份含配置和数据库，可能包含网盘凭据，请保存在安全位置。").foregroundStyle(.secondary)
            Link("OpenList 4.2.10 · 源码与 AGPL 许可",destination:URL(string:"https://github.com/OpenListTeam/OpenList/tree/v4.2.10")!)
        }
    }
    func saveBackup() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "OpenList-" + String(Int(Date().timeIntervalSince1970))
        guard panel.runModal() == .OK, let target = panel.url else { return }
        let source = server.home
        guard !target.resolvingSymlinksInPath().path.hasPrefix(source.resolvingSymlinksInPath().path + "/") else {
            server.problem = "请在数据目录之外保存备份。"; return
        }
        server.busy = true
        Task {
            defer { server.busy = false }
            do {
                try await Task.detached { try FileManager.default.copyItem(at:source,to:target) }.value
                server.note("数据目录已备份")
                NSWorkspace.shared.activateFileViewerSelecting([target])
            } catch { server.problem = error.localizedDescription }
        }
    }
    var records:some View {
        VStack(alignment:.leading,spacing:12) {
            Text("本次运行").font(.title2.bold())
            Text("仅显示服务状态变化，不保存内核的原始输出。").foregroundStyle(.secondary)
            ForEach(server.events.indices,id:\.self) { i in
                Divider()
                Text(server.events[i]).monospacedDigit().textSelection(.enabled)
            }
        }
    }
}

@MainActor final class Model: ObservableObject {
    @Published var address = "http://127.0.0.1:5244"
    @Published var token = ""
    @Published var path = "/"
    @Published var write = false
    @Published var busy = false
    @Published var message = "输入 OpenList 访问令牌，先验证目录。"
    @Published var domains = [NSFileProviderDomain]()

    @MainActor func reload() async {
        do { domains = try await NSFileProviderManager.domains() }
        catch { message = error.localizedDescription }
    }

    @MainActor func connect(_ register: Bool) {
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let url = URL(string:address), path.hasPrefix("/"), !token.isEmpty,
                      !token.contains(where: { $0.isNewline }) else { throw Failure.invalid }
                let root = try path.split(separator:"/").reduce("/") { try child($0,String($1)) }
                let api = API(Site(endpoint:try validated(url),token:token,root:root,writable:false))
                let user = try await api.account()
                let entries = try await api.list(root)
                message = "已读取 \(entries.count) 项"
                guard register else { return }
                guard !write || (user.permission & 152) == 152 else { throw Failure.unsupported }
                let id = UUID().uuidString
                let site = Site(endpoint:url,token:token,root:write ? try child(root,id) : root,writable:write)
                try site.save(id)
                do {
                    if write { try await API(site).createSpace() }
                    let domain = NSFileProviderDomain(identifier:.init(id),
                        displayName:"OpenList Drive · \(url.host ?? "") · \(id.prefix(5))")
                    try await NSFileProviderManager.add(domain)
                } catch {
                    if let query = try? Site.query(id) { SecItemDelete(query as CFDictionary) }
                    throw error
                }
                token = ""
                await reload()
                message = "已注册 \(site.root)"
            } catch { message = error.localizedDescription }
        }
    }
}

struct Connection: View {
    @StateObject private var model = Model()
    private var provisioned: Bool {
        #if PREVIEW
        return false
        #else
        return (Bundle.main.object(forInfoDictionaryKey: "DriveGroup") as? String)?.contains("$") == false
        #endif
    }

    var body: some View {
        Form {
            Section("OpenList 服务器") {
                TextField("服务地址", text:$model.address)
                SecureField("访问令牌", text:$model.token)
                TextField("远端目录", text:$model.path)
                if provisioned {
                    Toggle("注册时新建独立测试目录，允许写入和删除测试文件", isOn:$model.write)
                }
                HStack {
                    Button("验证连接") { model.connect(false) }
                    if provisioned {
                        Button("添加到 Finder") { model.connect(true) }.buttonStyle(.borderedProminent)
                    }
                    if model.busy { ProgressView().controlSize(.small) }
                }
                if !provisioned {
                    Text("临时签名预览版仅支持验证连接。注册 Finder 需要使用开发团队签名构建。")
                        .foregroundStyle(.secondary)
                }
                Text(model.message).foregroundStyle(.secondary).textSelection(.enabled)
            }.disabled(model.busy)
            if !model.domains.isEmpty {
                Section("Finder 位置") {
                    ForEach(model.domains,id:\.identifier) { domain in
                        HStack {
                            Text(domain.displayName)
                            Spacer()
                            Button("刷新根目录") {
                                NSFileProviderManager(for:domain)?.signalEnumerator(for:.rootContainer) { error in
                                    DispatchQueue.main.async { model.message = error?.localizedDescription ?? "已请求刷新" }
                                }
                            }
                            Button("打开") {
                                NSFileProviderManager(for:domain)?.getUserVisibleURL(for:.rootContainer) { url,error in
                                    DispatchQueue.main.async {
                                        if let url { NSWorkspace.shared.open(url) }
                                        else { model.message = error?.localizedDescription ?? "位置不可用" }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }.formStyle(.grouped).frame(minWidth:560,minHeight:380).task { if provisioned { await model.reload() } }
    }

}
#endif
