import Foundation
import SwiftUI
import AppKit
import OpenListCore
import OpenListSDK

private struct Film: Decodable, Identifiable, Sendable {
    let id, title, info, detail, poster, group, time: String
    let personal, favorite: Bool
}
private struct LibraryRoot: Decodable, Identifiable, Sendable {
    let id, title, site, path: String
    let personal, sync: Bool
    let count: Int
}
private struct Shelf: Decodable, Sendable {
    var items: [Film]?
    var roots: [LibraryRoot]?
    var total: Int?
    var message, error, next, plan: String?
}

// A single JSON request over stdin keeps tokens out of argv, disk and logs.
private enum CinemaWorker {
    static func send(_ data: Data) throws -> Shelf {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Cinema") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = dir.appendingPathComponent("node")
        child.arguments = ["--no-warnings", dir.appendingPathComponent("main.mjs").path]
        child.currentDirectoryURL = dir
        child.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("NODE_") }
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        return try JSONDecoder().decode(Shelf.self, from: result)
    }
}

struct CinemaView: View {
    @Bindable var coordinator: AppCoordinator
    @ViewState private var shelf = Shelf()
    @ViewState private var query = ""
    @ViewState private var path = ""
    @ViewState private var filter = "全部"
    @ViewState private var personal = true
    @ViewState private var syncMissing = true
    @ViewState private var token = ""
    @ViewState private var group = ""
    @ViewState private var offset = 0
    @ViewState private var pending = Set<String>()
    @ViewState private var detail: Film?
    @ViewState private var correction = ""
    @ViewState private var status = ""
    @ViewState private var busy = false
    @ViewState private var pause = false
    @ViewState private var scanning = false
    @ViewState private var plan = ""
    @ViewState private var mode = ""
    @ViewState private var removing: LibraryRoot?
    @ViewState private var managing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("媒体中心").font(.largeTitle.bold())
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if scanning {
                    Button(pause ? "正在暂停" : "暂停扫描") { pause = true }
                }
                Button("管理媒体库", systemImage: "folder.badge.gearshape") { managing.toggle() }
            }
            if managing { libraryTools.disabled(busy) }
            toolbar.disabled(busy)
            if !status.isEmpty {
                Text(status).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if (shelf.items ?? []).isEmpty {
                ContentUnavailableView("暂无匹配的视频", systemImage: "film.stack",
                    description: Text("在「全部文件」中右键视频目录，或从「管理媒体库」添加目录。"))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 270),spacing: 18)],spacing: 20) {
                        ForEach(shelf.items ?? []) { item in tile(item) }
                    }.padding(.vertical, 6)
                }.disabled(busy)
            }
            footer.disabled(busy)
        }
        .padding(22)
        .onAppear {
            path = coordinator.cinemaPath ?? coordinator.currentPath
            managing = coordinator.cinemaPath != nil
            coordinator.cinemaPath = nil
            request("list")
        }
        .onDisappear { pause = true }
        .sheet(item: $detail) { film in detailView(film) }
        .sheet(isPresented: Binding(get: { !plan.isEmpty }, set: { if !$0 { plan = "" } })) {
            VStack(alignment: .leading, spacing: 18) {
                Text("确认写入网盘").font(.title2.bold())
                Text("按下方顺序执行。遇到冲突会停止，已完成的操作不会自动撤销。")
                ScrollView { Text(plan).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                HStack {
                    Spacer()
                    Button("取消") { plan = "" }
                    Button("执行变更", role: .destructive) {
                        let confirmed = plan
                        plan = ""
                        request("organize", value: mode, confirm: confirmed)
                    }
                }
            }.padding(24).frame(width: 620, height: 410)
        }
        .alert("移除媒体库？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { root in
            Button("移除", role: .destructive) { request("remove", id: root.id) }
            Button("取消", role: .cancel) {}
        } message: { root in Text(root.title + "\n将移除本地索引及播放记录，保留网盘文件。") }
    }

    private var libraryTools: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(coordinator.selectedSite?.name ?? "未连接").lineLimit(1)
                TextField("OpenList 目录", text: $path)
                Button("保存并扫描") { reset(); request("add") }.buttonStyle(.borderedProminent)
            }
            HStack {
                Picker("类型",selection:$personal) {
                    Text("个人视频").tag(true)
                    Text("电影与剧集").tag(false)
                }.pickerStyle(.segmented).frame(width: 265)
                if personal {
                    Toggle("自动补齐缺失的 NFO 和封面并写回网盘原目录",isOn:$syncMissing)
                } else {
                    SecureField("TMDB Key 或读取令牌（可选）",text:$token)
                }
            }
            Text(personal ? "优先读取同名资料。已有文件会保留，关闭写回后仅在本机生成。" :
                "填写密钥后仅查询没有本地资料的影片。This product uses the TMDB API but is not endorsed or certified by TMDB.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                ForEach(shelf.roots ?? []) { root in
                    HStack {
                        Text(root.personal ? (root.sync ? "个人 · 写回" : "个人 · 本地") : "影视").font(.caption).foregroundStyle(.secondary)
                        Text(root.title).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if root.count > 0 { Button("继续扫描 (\(root.count))") { request("scan", id: root.id) } }
                        if root.site == coordinator.selectedSiteID?.uuidString {
                            Button("设置") {
                                path = root.path
                                personal = root.personal
                                syncMissing = root.sync
                            }
                        }
                        Button("重新扫描") { request("rescan", id: root.id) }
                        Button("移除") { removing = root }
                    }
                }
            }.frame(maxHeight: (shelf.roots ?? []).isEmpty ? 0 : 90)
        }.padding(12).background(.quaternary.opacity(0.5),in: RoundedRectangle(cornerRadius: 12))
    }

    private var toolbar: some View {
        HStack {
            if !group.isEmpty {
                Button("返回片库", systemImage: "chevron.left") { reset(); request("list") }
                Text("分集与版本").font(.headline)
            } else {
                Picker("",selection: $filter) {
                    ForEach(["全部","个人视频","电影","剧集","继续观看","历史","收藏","多版本","缺集","未匹配"],id: \.self) { Text($0) }
                }.frame(width: 138).onChange(of: filter) { _,_ in reset(); request("list") }
                TextField("搜索标题、年份、路径或来源", text: $query).onSubmit { reset(); request("list") }
                Button("搜索") { reset(); request("list") }
            }
            Spacer()
            Menu("整理 (\(pending.count))") {
                Button("预览批量改名") { organize("rename") }
                Button("预览生成 NFO") { organize("nfo") }
                Button("预览写入海报") { organize("poster") }
                Divider()
                Button("清空选择") { pending.removeAll() }
            }.frame(width: 130).disabled(pending.isEmpty)
        }
    }

    private var footer: some View {
        HStack {
            Text("共 \(shelf.total ?? 0) 项  ·  第 \(offset/60+1) 页")
            Spacer()
            Button("上页") { offset -= 60; pending.removeAll(); request("list") }.disabled(offset == 0)
            Button("下页") { offset += 60; pending.removeAll(); request("list") }.disabled(offset+60 >= (shelf.total ?? 0))
        }.font(.callout)
    }

    private func tile(_ film: Film) -> some View {
        VStack(alignment: .leading,spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Button {
                    if film.group.isEmpty { correction = ""; detail = film }
                    else { reset(); group = film.group; request("list") }
                } label: {
                    RoundedRectangle(cornerRadius: 12).fill(Color.indigo.opacity(0.14))
                        .aspectRatio(film.personal ? 16.0/9.0 : 2.0/3.0, contentMode: .fit)
                        .overlay {
                            if !film.poster.isEmpty, let image = NSImage(contentsOfFile: film.poster) {
                                Image(nsImage: image).resizable().scaledToFill()
                            } else {
                                VStack(spacing: 14) {
                                    Image(systemName: film.group.isEmpty ? "play.circle" : "rectangle.stack").font(.largeTitle)
                                    Text(film.title).font(.headline).lineLimit(3).multilineTextAlignment(.center)
                                }.padding()
                            }
                        }.clipShape(RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain)
                if !film.time.isEmpty {
                    Text(film.time).monospacedDigit().font(.caption).foregroundStyle(.white)
                        .padding(4).background(.black.opacity(0.65),in: RoundedRectangle(cornerRadius: 5))
                        .padding(8).frame(maxHeight: .infinity,alignment: .bottom)
                }
                if film.group.isEmpty {
                    Button {
                        if !pending.insert(film.id).inserted { pending.remove(film.id) }
                    } label: {
                        Image(systemName: pending.contains(film.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title2).foregroundStyle(.white).background(.black.opacity(0.5),in: Circle())
                    }.buttonStyle(.plain).padding(8).help("选择此版本进行批量整理")
                }
            }
            Text((film.favorite ? "♥ " : "") + film.title).font(.headline).lineLimit(1)
            Text(film.info).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private func detailView(_ film: Film) -> some View {
        VStack(alignment: .leading,spacing: 16) {
            Text(film.title).font(.title2.bold())
            ScrollView { Text(film.detail).textSelection(.enabled).frame(maxWidth: .infinity,alignment: .leading) }
            if !film.personal {
                HStack {
                    TextField("更正片名或输入 TMDB ID",text:$correction)
                    Button("锁定匹配") {
                        detail = nil
                        reset()
                        request("match",id:film.id,value:correction)
                    }.disabled(correction.isEmpty)
                }
            }
            HStack {
                Button("关闭") { detail = nil }
                Button(film.favorite ? "取消收藏" : "收藏") { detail = nil; request("fav",id:film.id) }
                Spacer()
                Button("播放 / 续播",systemImage:"play.fill") {
                    detail = nil
                    request("play",id:film.id)
                }.buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 560,height: 400)
    }

    private func reset() { group = ""; offset = 0; pending.removeAll() }
    private func organize(_ action: String) {
        mode = action
        request("organize",value:action)
    }
    private func request(_ op: String, id: String = "", value: String = "", confirm: String = "") {
        guard !busy else { return }
        busy = true
        pause = false
        scanning = ["add","rescan","scan"].contains(op)
        status = scanning ? "正在扫描，已完成的目录会自动保存…" : (op == "play" ? "正在使用 mpv 播放，按 J 切换字幕，按 # 切换音轨。" : "")
        Task { @MainActor in
            defer { busy = false; scanning = false }
            do {
                var command = op, target = id
                repeat {
                    var sites: [[String:Any]] = []
                    for s in coordinator.sites where s.enabled && !s.isWebDAV {
                        guard let client = coordinator.client(for:s.id) else { continue }
                        let auth = await client.currentToken() ?? ""
                        sites.append(["id":s.id.uuidString,"url":client.baseURL.absoluteString,"token":auth,
                                      "user":s.username,"name":s.name,"root":s.rootPath,"protected":s.readOnlyStoragePaths])
                    }
                    let request: [String:Any] = ["op":command,"id":target,"value":value,"confirm":confirm,
                        "sites":sites,"site":coordinator.selectedSiteID?.uuidString ?? "","db":coordinator.container.rootURL.path,
                        "kind":personal ? "personal" : "film","sync":personal && syncMissing,
                        "token":personal ? "" : token,"path":path,"query":query,"filter":filter,"group":group,"offset":offset,"ids":pending.sorted()]
                    let bytes = try JSONSerialization.data(withJSONObject: request)
                    let result = try await Task.detached { try CinemaWorker.send(bytes) }.value
                    if let error = result.error {
                        status = error
                        if scanning {
                            let fresh = try JSONSerialization.data(withJSONObject: ["op":"list","sites":sites,"db":coordinator.container.rootURL.path] as [String:Any])
                            shelf = try await Task.detached { try CinemaWorker.send(fresh) }.value
                            managing = true
                        }
                        break
                    }
                    shelf = result
                    if (result.roots ?? []).isEmpty { managing = true }
                    status = result.message ?? ""
                    plan = result.plan ?? ""
                    if !confirm.isEmpty { pending.removeAll() }
                    guard let next = result.next, !next.isEmpty else { break }
                    if pause { status = "扫描已暂停，可在管理媒体库中继续"; break }
                    command = "scan"; target = next
                } while true
            } catch { status = "媒体中心暂不可用，请使用完整安装包。\(error.localizedDescription)" }
        }
    }
}
