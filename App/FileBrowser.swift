import SwiftUI

struct DriveMount:Identifiable {
    let path:String
    let driver:String
    let total:Int
    let used:Int
    var id:String { path }
    var title:String { path == "/" ? driver : String(path.dropFirst()) }
    var local:Bool { driver == "Local" }
    init?(_ row:Record) {
        let mount = row.str("mount_path")
        guard !row.yes("disabled"), mount.hasPrefix("/") else { return nil }
        path = mount; driver = row.str("driver")
        let usage = row["mount_details"] as? Record
        total = usage?.num("total_space") ?? 0
        used = usage?.num("used_space") ?? 0
    }
}

enum FileSort { case name, size }
struct TransferEvent:Identifiable {
    let id = UUID()
    let name:String
    let upload:Bool
    let date = Date()
    var state = "传输中"
}
struct Crumb:Identifiable {
    let title:String
    let path:String
    var id:String { path }
}

extension NativeAdmin {
    var activeMount:DriveMount? {
        mounts.filter { $0.path == "/" || folder == $0.path || folder.hasPrefix($0.path+"/") }
            .max { $0.path.count < $1.path.count }
    }
    var crumbs:[Crumb] {
        var path = ""
        return folder.split(separator:"/").map { name in
            path += "/" + name
            return Crumb(title:String(name),path:path)
        }
    }
    var shown:[Entry] {
        files.filter { fileFilter.isEmpty || $0.name.localizedCaseInsensitiveContains(fileFilter) }
            .sorted { a,b in
                if a.is_dir != b.is_dir { return a.is_dir }
                if fileSort == .size && a.size != b.size { return reverseSort ? a.size > b.size : a.size < b.size }
                return a.name.localizedStandardCompare(b.name) == (reverseSort ? .orderedDescending : .orderedAscending)
            }
    }
    func goHistory(back:Bool) async throws {
        guard let path = back ? backStack.last : forwardStack.last else { return }
        let old = folder
        try await browse(path,history:false)
        if back { backStack.removeLast(); forwardStack.append(old) }
        else { forwardStack.removeLast(); backStack.append(old) }
    }
    func enter(_ item:Entry) async throws {
        guard item.is_dir else { throw Failure.invalid }
        try await browse(child(folder,item.name))
    }
    func navigate(_ path:String) { run { try await self.browse(path) } }
    func createFolder(_ name:String) async throws {
        guard folder != "/", !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw Failure.invalid }
        let target = try child(folder,name)
        guard !files.contains(where:{ $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw AdminIssue("当前目录已存在同名项目。")
        }
        try await call("fs/mkdir",["path":target])
        try await browse(folder,fresh:true)
        guard files.contains(where:{$0.is_dir && $0.name == name}) else { throw Failure.inconsistent }
        fileFilter = ""
        notice = "已创建文件夹 "+name
    }
    func transfer(_ name:String,upload:Bool,action:@escaping @MainActor () async throws -> Void) {
        run {
            let event = TransferEvent(name:name,upload:upload)
            self.transfers.insert(event,at:0)
            if self.transfers.count > 100 { self.transfers.removeLast() }
            do {
                try await action()
                if let i = self.transfers.firstIndex(where:{$0.id == event.id}) { self.transfers[i].state = "已完成" }
            } catch {
                if let i = self.transfers.firstIndex(where:{$0.id == event.id}) { self.transfers[i].state = "未完成" }
                throw error
            }
        }
    }
    func activate(_ item:Entry) {
        if item.is_dir { run { try await self.enter(item) }; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        if panel.runModal() == .OK, let url = panel.url {
            transfer(item.name,upload:false) { try await self.download(item,to:url) }
        }
    }
    func uploadFile() {
        let panel = NSOpenPanel()
        if panel.runModal() == .OK, let file = panel.url {
            transfer(file.lastPathComponent,upload:true) {
                _ = try await self.filesAPI(true).put(file,name:file.lastPathComponent,replacing:nil)
                try await self.browse(self.folder,fresh:true)
                self.notice = "已上传并回读校验"
            }
        }
    }
}

private let sky = Color(red:0.49,green:0.68,blue:0.99)
private let ink = Color(red:0.126,green:0.133,blue:0.151)
private let rail = Color(red:0.155,green:0.163,blue:0.187)
private let tile = Color(red:0.175,green:0.184,blue:0.215)

struct DriveSidebar:View {
    @ObservedObject var server:LocalServer
    func link(_ title:String,_ symbol:String,_ page:Int) -> some View {
        Button { server.page = page } label:{
            HStack(spacing:11) {
                Image(systemName:symbol).frame(width:20).foregroundStyle(server.page == page ? Color.accentColor : Color.secondary)
                Text(title).font(.system(size:14,weight:server.page == page ? .semibold : .regular))
                Spacer()
            }.padding(.horizontal,11).frame(height:37).contentShape(Rectangle())
                .background(server.page == page ? sky.opacity(0.22) : .clear,in:RoundedRectangle(cornerRadius:9))
        }.buttonStyle(.plain)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:8) {
                Image(systemName:"cloud").foregroundStyle(sky)
                Text("Drive").fontWeight(.semibold)
                Spacer()
                Button { server.dark.toggle() } label:{Image(systemName:server.dark ? "sun.max":"moon")}.buttonStyle(.plain).help("切换外观")
            }.font(.title2).padding(.horizontal,10).padding(.vertical,8)
            ScrollView {
                VStack(alignment:.leading,spacing:4) {
                    caption("个人空间")
                    link("本地服务","square.grid.2x2",0)
                    link("我的文件","folder",5)
                    link("传输任务","arrow.left.arrow.right",6)
                    link("运行记录","clock.arrow.circlepath",2)
                    if server.online, let admin = server.portal {
                        MountLinks(admin:admin,server:server)
                    }
                    caption("管理")
                    link("管理后台","server.rack",4)
                    link("远程连接","network",3)
                }
            }.scrollIndicators(.automatic)
            Divider()
            HStack(spacing:6) {
                Circle().fill(server.online ? Color.mint : .secondary).frame(width:8,height:8)
                Text("本地服务"+server.state).foregroundStyle(server.online ? Color.mint : .secondary)
                Spacer()
                Text("0.3.0").foregroundStyle(.secondary)
            }.font(.caption).padding(.horizontal,10).padding(.top,6)
            link("配置与备份","gearshape",1)
        }.padding(12).background(server.dark ? rail : Color(nsColor:.controlBackgroundColor))
    }
    func caption(_ title:String)->some View {
        Text(title).foregroundStyle(.secondary).font(.callout).padding(.leading,10).padding(.top,10).padding(.bottom,4)
    }
}

struct MountLinks:View {
    @ObservedObject var admin:NativeAdmin
    @ObservedObject var server:LocalServer
    var body:some View {
        VStack(alignment:.leading,spacing:3) {
            if admin.signedIn {
                Text("存储空间").foregroundStyle(.secondary).font(.callout).padding(.leading,10).padding(.top,12).padding(.bottom,5)
                if admin.mounts.isEmpty {
                    Button("管理存储") { server.page = 4 }.buttonStyle(.link).padding(.leading,10)
                }
                ForEach(admin.mounts) { mount in
                    Button {
                        server.page = 5
                        admin.navigate(mount.path)
                    } label:{
                        HStack(spacing:10) {
                            Image(systemName:mount.local ? "externaldrive":"cloud")
                                .foregroundStyle(mount.local ? Color.secondary : sky).frame(width:20)
                            Text(mount.title).lineLimit(1).truncationMode(.middle)
                            Spacer()
                        }.padding(.horizontal,11).frame(height:32).contentShape(Rectangle())
                            .background(server.page == 5 && admin.activeMount?.id == mount.id ? sky.opacity(0.13) : .clear,in:RoundedRectangle(cornerRadius:8))
                    }.buttonStyle(.plain).disabled(admin.busy).help(mount.driver+" · "+mount.path)
                }
            }
        }.task(id:admin.signedIn) { if admin.signedIn { await admin.refreshMounts() } }
    }
}

struct TransfersView:View {
    @ObservedObject var admin:NativeAdmin
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Text("传输任务").font(.largeTitle.bold())
            Text("本次会话的上传与下载").foregroundStyle(.secondary)
            if admin.transfers.isEmpty {
                ContentUnavailableView("暂无传输任务",systemImage:"arrow.left.arrow.right")
            } else {
                List(admin.transfers) { event in
                    HStack(spacing:12) {
                        Image(systemName:event.upload ? "arrow.up.circle" : "arrow.down.circle").foregroundStyle(sky)
                        Text(event.name).lineLimit(1)
                        Spacer()
                        Text(event.date,style:.time).foregroundStyle(.secondary)
                        Text(event.state)
                    }.padding(.vertical,6)
                }
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).padding(25)
    }
}

struct DriveFiles:View {
    @ObservedObject var admin:NativeAdmin
    @Environment(\.colorScheme) var scheme
    var dark:Bool { scheme == .dark }
    var blue:Color { dark ? sky : .accentColor }
    var body:some View {
        let items = admin.shown
        VStack(alignment:.leading,spacing:0) {
            heading.padding(.top,17)
            navigation.padding(.vertical,14)
            summary.padding(.bottom,13)
            if !admin.grid {
                HStack {
                    sort("名称",.name)
                    Spacer()
                    sort("大小",.size).frame(width:115,alignment:.trailing)
                    Text("状态").frame(width:72,alignment:.trailing)
                }.foregroundStyle(.secondary).padding(.horizontal,10).frame(height:36)
                Divider()
            }
            if items.isEmpty {
                ContentUnavailableView(admin.busy ? "正在载入…" : admin.fileFilter.isEmpty ? "此目录暂无文件" : "没有匹配的项目",systemImage:admin.fileFilter.isEmpty ? "folder" : "magnifyingglass")
            } else {
                ScrollView {
                    if admin.grid {
                        LazyVGrid(columns:[GridItem(.adaptive(minimum:124),spacing:10)],spacing:10) {
                            ForEach(items,id:\.name) { item in entry(item) }
                        }.padding(.vertical,8)
                    } else {
                        LazyVStack(spacing:0) {
                            ForEach(items,id:\.name) { item in
                                entry(item)
                                Divider()
                            }
                        }
                    }
                }.id(admin.folder)
            }
            Divider()
            HStack {
                Text("\(items.count) 个项目")
                Spacer()
                if admin.busy { ProgressView().controlSize(.small) }
                Text(admin.folder == "/" ? "点击存储空间进入" : "点击文件夹进入，点击文件下载")
            }.font(.callout).foregroundStyle(.secondary).frame(height:40)
        }.padding(.horizontal,26).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            .background(dark ? ink : Color(nsColor:.textBackgroundColor))
            .alert("新建文件夹",isPresented:$admin.createPrompt) {
                TextField("文件夹名称",text:$admin.newName)
                Button("取消",role:.cancel) {}
                Button("创建") { admin.run { try await admin.createFolder(admin.newName) } }
            }
    }
    var heading:some View {
        HStack(spacing:15) {
            Text("我的文件").font(.system(size:27,weight:.bold))
            Spacer()
            if admin.searching {
                TextField("搜索当前目录",text:$admin.fileFilter).textFieldStyle(.roundedBorder).frame(width:172)
            }
            Button { admin.searching.toggle(); if !admin.searching { admin.fileFilter = "" } } label: {
                Image(systemName:admin.searching ? "xmark.circle":"magnifyingglass")
            }.keyboardShortcut("f").help("搜索当前目录")
            Button { admin.grid = false } label:{ Image(systemName:"list.bullet").foregroundStyle(admin.grid ? Color.secondary : blue) }.help("列表视图")
            Button { admin.grid = true } label:{ Image(systemName:"square.grid.2x2").foregroundStyle(admin.grid ? blue : .secondary) }.help("网格视图")
            Button { admin.run { try await admin.browse(admin.folder,fresh:true); await admin.refreshMounts() } } label:{ Image(systemName:"arrow.clockwise") }.keyboardShortcut("r").help("刷新")
        }.buttonStyle(.plain).font(.system(size:16,weight:.medium))
    }
    var navigation:some View {
        HStack(spacing:12) {
            Button { admin.run { try await admin.goHistory(back:true) } } label:{ Image(systemName:"chevron.left") }
                .disabled(admin.backStack.isEmpty).keyboardShortcut("[").help("后退")
            Button { admin.run { try await admin.goHistory(back:false) } } label:{ Image(systemName:"chevron.right") }
                .disabled(admin.forwardStack.isEmpty).keyboardShortcut("]").help("前进")
            Button { admin.navigate((admin.folder as NSString).deletingLastPathComponent) } label:{ Image(systemName:"arrow.up") }
                .disabled(admin.folder == "/").keyboardShortcut(.upArrow,modifiers:.command).help("上一级")
            Divider().frame(height:16)
            Button { admin.navigate("/") } label: { Label("OpenList",systemImage:"cloud").foregroundStyle(blue) }
            let parts = admin.crumbs
            if parts.count > 3 {
                Menu("…") { ForEach(parts.dropLast(3)) { part in Button(part.title) { admin.navigate(part.path) } } }.fixedSize()
            }
            ForEach(parts.suffix(3)) { part in
                Image(systemName:"chevron.right").foregroundStyle(.secondary).font(.caption)
                Button(part.title) { admin.navigate(part.path) }.lineLimit(1).truncationMode(.middle).help(part.path)
                    .fontWeight(part.path == admin.folder ? .semibold:.regular)
            }
            Spacer(minLength:0)
            Menu {
                Button("新建文件夹…") { admin.newName = ""; admin.createPrompt = true }
                Button("上传文件…") { admin.uploadFile() }
            } label: {
                Label("新建",systemImage:"plus").font(.headline).foregroundStyle(.white).padding(.horizontal,12).frame(height:32)
                    .background(Color(red:0.22,green:0.43,blue:0.81),in:RoundedRectangle(cornerRadius:9))
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(admin.folder == "/").help(admin.folder == "/" ? "请先进入存储空间" : "新建文件夹或上传")
        }.buttonStyle(.plain).frame(height:34)
    }
    func stat(_ title:String,_ value:String,_ hint:String)->some View {
        VStack(alignment:.leading,spacing:4) {
            Text(title).foregroundStyle(.secondary)
            Text(value).font(.system(size:24,weight:.semibold,design:.rounded)).lineLimit(1).minimumScaleFactor(0.7)
            Text(hint).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    func size(_ value:Int64)->String { ByteCountFormatter.string(fromByteCount:value,countStyle:.file) }
    var summary:some View {
        let mount = admin.activeMount
        let count = admin.files.filter(\.is_dir).count
        let total = admin.files.reduce(Int64(0)) { sum,item in item.is_dir ? sum : sum.addingReportingOverflow(max(0,item.size)).partialValue }
        return VStack(spacing:12) {
            HStack(spacing:20) {
                if let m = mount,m.total > 0,m.used >= 0 {
                    stat(m.local ? "本地存储已用" : "云端存储已用",size(Int64(m.used)),"共 "+size(Int64(m.total)))
                } else if let m = mount {
                    stat("当前存储",m.title,m.driver+" · 未返回容量")
                } else {
                    stat("存储空间","\(admin.mounts.count) 个","已启用的挂载")
                }
                stat("当前目录文件",size(total),"\(count) 个文件夹 · \(admin.files.count-count) 个文件，不含子目录")
            }
            if let m = mount,m.total > 0,m.used >= 0 {
                ProgressView(value:min(1,Double(m.used)/Double(m.total))).tint(blue)
            }
        }.padding(16).background(dark ? tile : Color.accentColor.opacity(0.07),in:RoundedRectangle(cornerRadius:14))
    }
    func sort(_ name:String,_ field:FileSort)->some View {
        Button {
            if admin.fileSort == field { admin.reverseSort.toggle() }
            else { admin.fileSort = field; admin.reverseSort = field == .size }
        } label:{
            HStack(spacing:5) {
                Text(name)
                if admin.fileSort == field { Image(systemName:admin.reverseSort ? "chevron.down":"chevron.up").font(.caption2) }
            }
        }.buttonStyle(.plain)
    }
    func icon(_ entry:Entry)->String {
        if entry.is_dir { return "folder" }
        switch (entry.name as NSString).pathExtension.lowercased() {
        case "zip","rar","7z","tar","gz":return "doc.zipper"
        case "mov","mp4","mkv","avi":return "film"
        case "jpeg","jpg","png","webp","heic","gif":return "photo"
        case "mp3","flac","m4a","wav":return "music.note"
        default:return "doc.text"
        }
    }
    func entry(_ item:Entry)->some View {
        let local = admin.activeMount?.local ?? false
        let fileSize = item.is_dir || item.size < 0 ? "—" : size(item.size)
        return Button { admin.activate(item) } label:{
            Group {
                if admin.grid {
                    VStack(spacing:9) {
                        Image(systemName:icon(item)).font(.system(size:36)).foregroundStyle(item.is_dir ? blue : Color.secondary)
                        Text(item.name).lineLimit(2).truncationMode(.middle)
                        Text(item.is_dir ? "文件夹" : fileSize).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity).frame(height:118)
                } else {
                    HStack(spacing:10) {
                        Image(systemName:icon(item)).font(.system(size:17)).foregroundStyle(item.is_dir ? blue : Color.secondary).frame(width:22)
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(fileSize).foregroundStyle(.secondary).monospacedDigit().frame(width:115,alignment:.trailing)
                        Image(systemName:local ? "externaldrive" : "cloud").foregroundStyle(blue)
                            .frame(width:62,alignment:.trailing).help(local ? "本地存储" : "OpenList 挂载")
                    }.font(.system(size:14)).padding(.horizontal,10).frame(height:51)
                }
            }.frame(maxWidth:.infinity).contentShape(Rectangle())
                .background(admin.hoveredPath == item.name ? blue.opacity(0.13) : .clear,in:RoundedRectangle(cornerRadius:8))
        }.buttonStyle(.plain).accessibilityLabel((item.is_dir ? "进入 " : "下载 ")+item.name)
            .onHover { hovering in
                if hovering { admin.hoveredPath = item.name } else if admin.hoveredPath == item.name { admin.hoveredPath = nil }
            }
            .contextMenu {
                Button(item.is_dir ? "进入文件夹" : "下载到…") { admin.activate(item) }
                Button("复制路径") {
                    if let path = try? child(admin.folder,item.name) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(path,forType:.string)
                    }
                }
            }
    }
}
