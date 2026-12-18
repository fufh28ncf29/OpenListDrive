import SwiftUI
import AVKit
import WebKit

@main struct DriveApp: App {
    @State private var drive: Drive?
    @State private var problem = ""
    @State private var attempt = 0
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            Group {
                if let drive { Home(drive:drive) }
                else if problem.isEmpty { ProgressView("正在启动本机 OpenList…") }
                else {
                    ContentUnavailableView {
                        Label("启动失败",systemImage:"exclamationmark.triangle")
                    } description: { Text(problem) } actions: { Button("重试") { attempt += 1 } }
                }
            }
            .task(id:attempt) {
                problem = ""
                do { drive = try await Server.shared.connect() }
                catch { problem = error.localizedDescription }
            }
            .onChange(of:phase) { _, new in
                if new == .background { Server.shared.flush(); Task { await Images.shared.clear() } }
            }
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)) { _ in
                Task { await Images.shared.clear() }
            }
        }
    }
}

struct Home: View {
    let drive: Drive
    @AppStorage("source") private var source = ""
    @AppStorage("fill") private var fill = false
    @State private var tab = 0
    @State private var admin = false
    var body: some View {
        TabView(selection:$tab) {
            NavigationStack {
                Browser(drive:drive,path:"/",configure:{ admin = true }) { source = $0; tab = 1 }
            }.tabItem { Label("文件",systemImage:"folder") }.tag(0)
            NavigationStack {
                if source.isEmpty {
                    ContentUnavailableView {
                        Label("时光相册",systemImage:"photo.stack")
                    } description: { Text("在文件中打开 Crypt 解密目录，选择「设为时光相册」。只读取云端内容。") }
                    actions: { Button("选择目录") { tab = 0 } }
                } else {
                    Gallery(drive:drive,path:source,fill:fill).id(source)
                }
            }.tabItem { Label("时光",systemImage:"photo.on.rectangle.angled") }.tag(1)
            NavigationStack {
                Form {
                    Section("本机 OpenList") {
                        Label(drive.base.absoluteString,systemImage:"checkmark.circle.fill").foregroundStyle(.teal)
                        Button("管理存储与 Crypt") { admin = true }
                        Text("先添加加密文件所在的存储，再添加 Crypt 驱动，使用原有密钥和参数。请为源存储使用只读账户。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section("时光相册") {
                        Text(source.isEmpty ? "尚未选择目录" : source)
                        Toggle("允许读取小图原件生成预览",isOn:$fill)
                        Text("默认只请求前 96 KiB。开启后，缺少预览的照片可能额外读取最多 8 MiB 原件。不会上传或写回。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("清除内存缩略图") { Task { await Images.shared.clear() } }
                        if !source.isEmpty { Button("移除相册入口") { source = "" } }
                    }
                    Section("关于") {
                        Text("OpenList Drive · Mobile Preview")
                        Link("AGPL-3.0 · 源码",destination:URL(string:"https://github.com/fufh28ncf29/OpenListDrive/tree/mobile/local-drive/mobile")!)
                    }
                }.navigationTitle("设置")
            }.tabItem { Label("设置",systemImage:"gearshape") }.tag(2)
        }.tint(.teal)
        .sheet(isPresented:$admin) {
            NavigationStack {
                Admin(drive:drive).navigationTitle("本机管理").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { admin = false } }
            }
        }
    }
}

struct Admin: UIViewRepresentable {
    let drive: Drive
    class Delegate: NSObject, WKNavigationDelegate {
        let base: URL
        init(_ base: URL) { self.base = base }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy)->Void) {
            let u = action.request.url
            decisionHandler(u?.scheme == "http" && u?.host == "127.0.0.1" && u?.port == base.port ? .allow : .cancel)
        }
    }
    func makeCoordinator() -> Delegate { Delegate(drive.base) }
    func makeUIView(context:Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let token = String(decoding:try! JSONEncoder().encode(drive.token),as:UTF8.self)
        let script = "if(location.origin==='\(drive.base.absoluteString)'){localStorage.setItem('token',\(token))}"
        config.userContentController.addUserScript(WKUserScript(source:script,injectionTime:.atDocumentStart,forMainFrameOnly:true))
        let view = WKWebView(frame:.zero,configuration:config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url:drive.base.appendingPathComponent("@manage/storages")))
        return view
    }
    func updateUIView(_ view: WKWebView,context:Context) {}
}

struct Browser: View {
    let drive: Drive
    let path: String
    let configure: () -> Void
    let select: (String) -> Void
    @State private var items = [Entry]()
    @State private var next = 1
    @State private var loading = false
    @State private var error = ""
    @State private var selected: Entry?
    var body: some View {
        List {
            if path != "/" {
                Button { select(path) } label: { Label("设为时光相册",systemImage:"photo.badge.plus") }
            }
            ForEach(items) { item in
                if item.is_dir {
                    NavigationLink { Browser(drive:drive,path:item.id,configure:configure,select:select) } label: {
                        Label(item.name,systemImage:"folder.fill")
                    }
                } else {
                    Button { selected = item } label: {
                        Label(item.name,systemImage:item.video ? "film" : item.photo ? "photo" : "doc")
                            .foregroundStyle(.primary)
                    }.disabled(!item.photo && !item.video)
                }
            }
            if loading { ProgressView() }
            else if !error.isEmpty { Text(error); Button("重试") { Task { await load(false) } } }
            else if next > 0 { Button("加载更多") { Task { await load(false) } } }
            if path == "/" { Button("添加或管理存储",action:configure) }
        }
        .navigationTitle(path == "/" ? "文件" : (path as NSString).lastPathComponent)
        .toolbar { Button { Task { await load(true) } } label: { Image(systemName:"arrow.clockwise") } }
        .task { if items.isEmpty { await load(true) } }
        .refreshable { await load(true) }
        .fullScreenCover(item:$selected) { Viewer(item:$0,base:drive.base,paired:nil) }
    }
    private func load(_ refresh: Bool) async {
        guard !loading else { return }
        loading = true; error = ""
        defer { loading = false }
        if refresh { next = 1; items = [] }
        do {
            let page = try await drive.list(path,page:next,refresh:refresh)
            items += page.content ?? []
            next = items.count >= page.total || page.content?.isEmpty != false ? 0 : next+1
        } catch { self.error = error.localizedDescription }
    }
}

struct Gallery: View {
    let drive: Drive
    let path: String
    let fill: Bool
    @State private var cursor: Cursor?
    @State private var dates: [(String,[Entry])] = []
    @State private var selected: Entry?
    @State private var failure = ""
    @State private var more = 0
    @State private var busy = false
    @State private var lastRun = -1
    @Environment(\.scenePhase) private var phase
    var body: some View {
        ScrollView {
            LazyVGrid(columns:[GridItem(.adaptive(minimum:96),spacing:2)],spacing:2,pinnedViews:[.sectionHeaders]) {
                ForEach(dates.indices,id:\.self) { i in
                    Section {
                        ForEach(dates[i].1) { item in
                            Button { selected = item } label: {
                                Tile(item:item,base:drive.base,fill:fill,live:item.photo && cursor?.movies[item.stem] != nil)
                            }.buttonStyle(.plain)
                        }
                    } header: {
                        Text(dates[i].0).font(.headline).padding(10).frame(maxWidth:.infinity,alignment:.leading).background(.regularMaterial)
                    }
                }
            }
            if busy { ProgressView().padding() }
            if !failure.isEmpty { Text(failure).font(.footnote) }
            if !busy && cursor?.queue.isEmpty == false {
                Button("继续读取目录") { more += 1 }.padding()
            } else if !busy && dates.isEmpty { Text("暂无可显示的照片或视频").padding() }
        }
        .navigationTitle("时光相册")
        .toolbar {
            Button { cursor = nil; dates = []; more += 1 } label: { Image(systemName:"arrow.clockwise") }.disabled(busy)
        }
        .task(id:more) {
            if lastRun != more {
                lastRun = more
                await scan()
            }
        }
        .fullScreenCover(item:$selected) { item in
            SequenceViewer(first:item,items:dates.flatMap { $0.1 },base:drive.base,movies:cursor?.movies ?? [:])
        }
    }
    private func scan() async {
        guard !busy else { return }
        busy = true; failure = ""
        defer { busy = false }
        var c = cursor ?? Cursor(root:path)
        for step in 0..<12 {
            guard !Task.isCancelled, phase != .background, let dir = c.queue.first else { break }
            do {
                let batch = try await drive.list(dir,page:c.page,refresh:c.page == 1 && more > 0)
                try Task.checkCancellation()
                c.accept(batch)
                if step == 0 || step % 4 == 3 { dates = c.sections }
            } catch {
                if !Task.isCancelled { failure = "\(dir) · \(error.localizedDescription)" }
                break
            }
        }
        cursor = c; dates = c.sections
    }
}

struct Tile: View {
    let item: Entry
    let base: URL
    let fill: Bool
    let live: Bool
    @State private var image: UIImage?
    var body: some View {
        Color(uiColor:.secondarySystemBackground).aspectRatio(1,contentMode:.fit)
            .overlay {
                if let image { Image(uiImage:image).resizable().scaledToFill() }
                else {
                    VStack { Image(systemName:item.video ? "play.circle.fill":"photo"); Text(item.name).font(.caption2).lineLimit(1).truncationMode(.middle) }
                        .foregroundStyle(.secondary).padding(4)
                }
            }.clipped().overlay(alignment:.bottomTrailing) {
                if item.video && image != nil { Image(systemName:"play.fill").padding(5).background(.thinMaterial) }
            }.overlay(alignment:.topLeading) {
                if live { Image(systemName:"livephoto").padding(4).background(.thinMaterial) }
            }
            .task(id:item.key + String(fill)) {
                guard item.photo || item.thumbnail(base) != nil else { return }
                image = try? await Images.shared.load(item,base:base,large:false,allowFull:fill)
            }.onDisappear { image = nil }
    }
}

struct SequenceViewer: View {
    let first: Entry
    let items: [Entry]
    let base: URL
    let movies: [String:Entry]
    @State private var index: Int?
    var body: some View {
        let position = index ?? items.firstIndex(where:{ $0.id == first.id }) ?? 0
        let item = items.indices.contains(position) ? items[position] : first
        Viewer(item:item,base:base,paired:item.photo ? movies[item.stem] : nil)
            .id(item.id)
            .simultaneousGesture(DragGesture(minimumDistance:40).onEnded { event in
                let delta = event.translation
                guard abs(delta.width) > 1.5 * abs(delta.height), abs(delta.width) > 60 else { return }
                let next = position + (delta.width < 0 ? 1 : -1)
                if items.indices.contains(next) { index = next }
            })
    }
}

struct Viewer: View {
    let item: Entry
    let base: URL
    let paired: Entry?
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var failure = false
    @State private var zoom = false
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player { VideoPlayer(player:player) }
            else if let image {
                Image(uiImage:image).resizable().scaledToFit().scaleEffect(zoom ? 2 : 1)
                    .onTapGesture(count:2) { zoom.toggle() }
            } else if failure { Text("无法预览此图片（上限 48 MiB）") }
            else { ProgressView().tint(.white) }
        }
        .safeAreaInset(edge:.top) {
            HStack {
                Button("关闭") { dismiss() }
                Spacer()
                Text(item.name).font(.caption).lineLimit(1)
                Spacer()
                if let paired {
                    Button(player == nil ? "实况" : "照片") {
                        if player != nil { player?.pause(); player = nil }
                        else { play(paired) }
                    }
                }
            }.padding().background(.black)
        }.foregroundStyle(.white).preferredColorScheme(.dark)
        .task {
            if item.video { play(item) }
            else { image = try? await Images.shared.load(item,base:base,large:true,allowFull:false); failure = image == nil }
        }.onDisappear { player?.pause(); player = nil }
    }
    private func play(_ entry:Entry) { player = AVPlayer(url:entry.proxy(base)); player?.play() }
}
