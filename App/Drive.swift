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
    @Published var dark = (UserDefaults.standard.object(forKey:"driveDark") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(dark,forKey:"driveDark") }
    }
    @Published var reset = false
    @Published var reveal = false
    @Published var busy = false
    @Published var portal: NativeAdmin?
    @Published var online = false
    @Published var events = [String]()
    @Published var problem = ""
    @Published var password = ""
    @Published var account = "admin"
    @Published var process: Process?
    var state:String { busy ? "处理中" : online ? "运行中" : process == nil ? "已停止" : "等待响应" }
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
    func showSection(_ page:Int) {
        guard online, process?.isRunning == true else { return }
        if portal == nil { portal = NativeAdmin(origin:address) }
        self.page = page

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
            portal = NativeAdmin(origin:address)
            portal?.accept(token)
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
        server.showSection(4)
        guard server.page == 4, let admin = server.portal, admin.signedIn else { throw ServiceError.setup }
        try await admin.reload()
        try await admin.edit()
        guard let storage = admin.draft, storage.driver == "Local" else { throw Failure.inconsistent }
        let root = home.appendingPathComponent("native-fixture")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try Data("native".utf8).write(to:root.appendingPathComponent("样本.txt"))
        storage.values["mount_path"] = "/test"
        storage.values["root_folder_path"] = root.path
        try await admin.save(storage)
        print("PASS native storage create",admin.drivers.count)
        server.showSection(5)
        try await admin.browse("/test")
        guard server.page == 5,admin.files.first?.name == "样本.txt" else { throw Failure.inconsistent }
        print("PASS native file listing")
        guard admin.mounts.contains(where:{$0.path == "/test"}) else { throw Failure.inconsistent }
        try await admin.createFolder("二级目录")
        guard let sub = admin.files.first(where:{$0.name == "二级目录"}) else { throw Failure.inconsistent }
        admin.activate(sub)
        for _ in 0..<100 where admin.busy { try await Task.sleep(nanoseconds:100_000_000) }
        guard admin.folder == "/test/二级目录",admin.crumbs.last?.path == admin.folder else { throw Failure.inconsistent }
        try await admin.goHistory(back:true)
        admin.fileFilter = "样本"
        guard admin.folder == "/test",admin.shown.count == 1,admin.shown.first?.name == "样本.txt" else { throw Failure.inconsistent }
        try await admin.goHistory(back:false)
        guard admin.folder == "/test/二级目录",admin.fileFilter.isEmpty else { throw Failure.inconsistent }
        try await admin.browse("/test")
        print("PASS mounted sidebar, mkdir, enter, breadcrumbs, search and history")
        try await MediaProbe.test(admin,root:root)
        server.showSection(4)
        guard let row = admin.rows.first else { throw Failure.inconsistent }
        try await admin.edit(row)
        guard let edit = admin.draft else { throw Failure.inconsistent }
        edit.values["remark"] = "native test"
        try await admin.save(edit)
        guard admin.rows.first?.str("remark") == "native test" else { throw Failure.inconsistent }
        try await admin.change(row,action:"disable")
        try await admin.change(row,action:"enable")
        print("PASS native storage edit disable enable")
        admin.tab = .setting
        try await admin.reload()
        guard let title = admin.rows.first(where:{$0.str("key") == "site_title"}) else { throw Failure.inconsistent }
        try await admin.edit(title)
        guard let site = admin.draft else { throw Failure.inconsistent }
        site.values["site_title"] = "Native Smoke"
        try await admin.save(site)
        print("PASS native setting save and readback")
        admin.tab = .user
        try await admin.reload()
        guard admin.rows.contains(where:{$0.num("role") == 2}) else { throw Failure.inconsistent }
        try await admin.edit()
        guard let user = admin.draft else { throw Failure.inconsistent }
        user.values["username"] = "smoke"
        user.values["password"] = UUID().uuidString
        user.values["base_path"] = "/test"
        try await admin.save(user)
        print("PASS native user creation")
        admin.tab = .meta
        try await admin.reload()
        try await admin.edit()
        guard let rule = admin.draft else { throw Failure.inconsistent }
        rule.values["path"] = "/test"
        rule.values["readme"] = "Smoke"
        try await admin.save(rule)
        print("PASS native metadata")
        admin.clear()
        admin.password = server.password
        try await admin.login()
        print("PASS native manual login")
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
        Window("OpenList Drive · 0.4.0",id:"main") {
            Console(server:server)
                .onAppear { lifecycle.service = server }
        }.defaultSize(width:1180,height:760)
        MenuBarExtra("OpenList Drive",systemImage:server.online ? "externaldrive.fill.badge.checkmark" : "externaldrive") {
            Text(server.online ? server.address : "OpenList · " + server.state)
            Button("显示控制中心") { server.page = 0; openWindow(id:"main"); NSApp.activate(ignoringOtherApps:true) }
            Divider()
            Button("管理后台") { server.showSection(4); openWindow(id:"main"); NSApp.activate(ignoringOtherApps:true) }.disabled(!server.online)
            Button("我的文件") { server.showSection(5); openWindow(id:"main"); NSApp.activate(ignoringOtherApps:true) }.disabled(!server.online)
            Button("在 Finder 中连接") { server.finder() }.disabled(!server.online)
            Controls(server:server)
            Divider()
            Button("退出并停止服务") { NSApp.terminate(nil) }.disabled(server.busy)
        }
    }
}

extension LocalServer {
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
            DriveSidebar(server:server)
                .navigationSplitViewColumnWidth(min:198,ideal:226,max:300)
        } detail: {
            if let page = server.page, page == 4 || page == 5 || page == 6 {
                Group {
                    if server.online, let portal = server.portal {
                        WorkspacePane(admin:portal,page:page)
                    } else if server.online {
                        ProgressView().task { server.showSection(page) }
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
                }.navigationTitle(page == 4 ? "管理后台" : "OpenList Drive")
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
        .preferredColorScheme(server.dark ? .dark : .light)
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
                    Text("原生版 0.4.0   ·   OpenList 4.2.10").foregroundStyle(.secondary)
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
                        Button("管理后台") { server.showSection(4) }.disabled(!server.online)
                    }.controlSize(.large)
                }.padding(12)
            }
            if server.password.isEmpty && !FileManager.default.fileExists(atPath:server.config.path) {
                Label("首次启动将自动创建管理员账号。登录后台后，在「存储」中添加网盘。",systemImage:"info.circle").foregroundStyle(.secondary)
            }
            HStack {
                Button { server.showSection(5) } label: { Label("浏览文件",systemImage:"folder") }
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
            Toggle("深色外观",isOn:$server.dark)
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
            Text("OpenList 4.2.10 · AGPL v3   github.com/OpenListTeam/OpenList").textSelection(.enabled).foregroundStyle(.secondary)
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
