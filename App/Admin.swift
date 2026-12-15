import SwiftUI

typealias Record = [String:Any]
extension Dictionary where Key == String, Value == Any {
    func str(_ k:String) -> String { self[k] as? String ?? "" }
    func num(_ k:String) -> Int { self[k] as? Int ?? 0 }
    func yes(_ k:String) -> Bool { self[k] as? Bool ?? false }
    func rows(_ k:String) -> [Record] { self[k] as? [Record] ?? [] }
}
struct AdminIssue:LocalizedError {
    let text:String
    init(_ s:String) { text = s }
    var errorDescription:String? { text }
}
enum AdminTab:String, CaseIterable {
    case storage = "存储", setting = "站点设置", user = "用户", meta = "元信息"
    var route:String {
        switch self { case .storage:return "storage"; case .setting:return "setting"; case .user:return "user"; case .meta:return "meta" }
    }
    var key:String {
        switch self { case .storage:return "mount_path"; case .setting:return "key"; case .user:return "username"; case .meta:return "path" }
    }
}
let groupNames = ["其他","站点","样式","预览","全局","离线下载","索引","单点登录","LDAP","S3","FTP","流量","媒体","转码"]
let labels = ["mount_path":"挂载路径","remark":"备注","order":"排序","root_folder_path":"根目录","root_folder_id":"根目录 ID","cache_expiration":"缓存时间","web_proxy":"使用代理","disable_index":"禁止索引","enable_sign":"启用签名","site_title":"站点标题","logo":"站点图标","favicon":"标签页图标","username":"用户名","password":"密码","base_path":"起始目录","disabled":"禁用账号","path":"目录","hide":"隐藏规则","readme":"说明","header":"页头","p_sub":"密码应用于子目录","h_sub":"隐藏规则应用于子目录","r_sub":"说明应用于子目录","header_sub":"页头应用于子目录","write":"允许写入","w_sub":"写入应用于子目录","directory_size":"计算目录大小","thumbnail":"生成缩略图","refresh_token":"刷新令牌","access_token":"访问令牌","cookie":"Cookie","endpoint":"服务端点","order_by":"排序字段","order_direction":"排序方向","extract_folder":"文件夹排列","custom_cache_policies":"自定义缓存规则","seed_policy":"传输种子策略","client_id":"客户端 ID","client_secret":"客户端密钥"]
func sensitive(_ key:String)->Bool {
    ["password","token","secret","cookie","key","credential","auth","passcode","session"].contains { key.lowercased().contains($0) }
}

@MainActor final class NativeAdmin:ObservableObject {
    let origin:String
    private let session:URLSession
    private var token = ""
    @Published var signedIn = false
    @Published var name = "admin"
    @Published var password = ""
    @Published var otp = ""
    @Published var busy = false
    @Published var notice = ""
    @Published var problem = ""
    @Published var tab:AdminTab = .storage
    @Published var rows = [Record]()
    @Published var drivers = [String:Record]()
    @Published var search = ""
    @Published var group = 1
    @Published var draft:AdminDraft?
    @Published var folder = "/"
    @Published var files = [Entry]()
    @Published var pending:Record?
    init(origin:String) {
        self.origin = origin
        let conf = URLSessionConfiguration.ephemeral
        conf.urlCache = nil
        conf.httpCookieStorage = nil
        conf.urlCredentialStorage = nil
        conf.timeoutIntervalForRequest = 25
        session = URLSession(configuration:conf,delegate:NoRedirect(),delegateQueue:nil)
    }
    func close() { session.invalidateAndCancel(); clear() }
    func clear() {
        token = ""; password = ""; otp = ""; signedIn = false; rows = []; drivers = [:]
        files = []; folder = "/"; draft = nil; pending = nil; search = ""; notice = ""
    }
    func accept(_ value:String) { token = value; signedIn = !value.isEmpty }
    func run(_ action:@escaping @MainActor () async throws ->Void) {
        guard !busy else { return }
        busy = true; problem = ""; notice = ""
        Task {
            defer { busy = false }
            do { try await action() }
            catch { problem = error.localizedDescription }
        }
    }
    @discardableResult func call(_ route:String,_ body:Any? = nil) async throws -> Any {
        guard let url = URL(string:origin+"/api/"+route),url.host == "127.0.0.1",url.scheme == "http" else { throw Failure.invalid }
        var r = URLRequest(url:url)
        if !token.isEmpty { r.setValue(token,forHTTPHeaderField:"Authorization") }
        if let body {
            r.httpMethod = "POST"
            r.setValue("application/json",forHTTPHeaderField:"Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject:body)
        }
        let (data,response) = try await session.data(for:r)
        guard response.url == url, let obj = try JSONSerialization.jsonObject(with:data) as? Record else { throw Failure.inconsistent }
        let code = obj.num("code")
        if code == 401 || code == 403 {
            if code == 401 { clear() }
            throw AdminIssue("请检查管理员账号、密码、验证码和访问权限。")
        }
        guard code == 200 else { throw AdminIssue("OpenList 返回错误（\(code)）。请检查配置与权限，刷新后确认是否已写入。") }
        return obj["data"] ?? NSNull()
    }
    func login() async throws {
        let input = ["username":name,"password":password,"otp_code":otp]
        password = ""; otp = ""
        guard let response = try await call("auth/login",input) as? Record,!response.str("token").isEmpty else { throw AdminIssue("请检查管理员凭据。") }
        token = response.str("token")
        guard let me = try await call("me") as? Record, me.num("role") == 2 else { clear(); throw AdminIssue("请使用本机管理员账号。") }
        signedIn = true
    }
    func load(_ kind:AdminTab) async throws -> [Record] {
        if kind == .setting {
            guard let data = try await call("admin/setting/list") as? [Record] else { throw Failure.inconsistent }
            return data.filter { $0.num("flag") < 3 && $0.str("key") != "token" }.sorted { $0.num("index") < $1.num("index") }
        }
        var result = [Record](), seen = Set<Int>()
        for page in 1...1000 {
            guard let data = try await call("admin/"+kind.route+"/list?page=\(page)&per_page=100") as? Record, let total = data["total"] as? Int else { throw Failure.inconsistent }
            let batch = data.rows("content")
            for item in batch {
                guard seen.insert(item.num("id")).inserted else { throw Failure.inconsistent }
                result.append(item)
            }
            if result.count == total { return result }
            if batch.isEmpty || result.count > total { throw Failure.inconsistent }
        }
        throw Failure.inconsistent
    }
    func reload() async throws {
        let kind = tab
        let data = try await load(kind)
        if tab == kind { rows = data }
    }
    func edit(_ item:Record = [:]) async throws {
        var data = item
        if tab == .storage {
            if drivers.isEmpty {
                guard let registry = try await call("admin/driver/list") as? [String:Record], !registry.isEmpty else { throw Failure.inconsistent }
                drivers = registry
            }
            if let id = item["id"] as? Int {
                guard let current = try await call("admin/storage/get?id=\(id)") as? Record else { throw Failure.inconsistent }
                data = current
            }
        }
        draft = try AdminDraft(tab,data,drivers)
    }
    func save(_ form:AdminDraft) async throws {
        let value = try form.payload()
        let kind = form.kind
        var id = value.num("id")
        if kind == .setting {
            let old = try await call("admin/setting/get?key="+value.str("key")) as? Record
            guard old?.str("value") == form.original.str("value") else { throw AdminIssue("设置已改变，请重新载入。") }
            try await call("admin/setting/save",[value])
        } else {
            let creating = id == 0
            let result = try await call("admin/"+kind.route+(creating ? "/create" : "/update"),value) as? Record
            if creating { id = result?.num("id") ?? 0 }
        }
        let list = try await load(kind)
        guard let actual = list.first(where:{ $0.str(kind.key) == value.str(kind.key) && (id == 0 || $0.num("id") == id) }) else { throw Failure.inconsistent }
        if kind == .setting && actual.str("value") != value.str("value") { throw Failure.inconsistent }
        if kind == .storage && actual.str("driver") != value.str("driver") { throw Failure.inconsistent }
        if kind == .user && actual.num("permission") != value.num("permission") { throw Failure.inconsistent }
        rows = list; draft = nil; search = ""; notice = "已保存并重新读取配置"
    }
    func change(_ item:Record, action:String) async throws {
        let id = item.num("id")
        guard id > 0, tab != .setting, tab != .user || item.num("role") == 0 else { throw Failure.invalid }
        try await call("admin/"+tab.route+"/\(action)?id=\(id)",Record())
        try await reload()
        let actual = rows.first { $0.num("id") == id }
        guard action == "delete" ? actual == nil : actual?.yes("disabled") == (action == "disable") else { throw Failure.inconsistent }
        notice = "操作已确认"
    }
    func filesAPI(_ writable:Bool = false) throws -> API {
        guard signedIn, let url = URL(string:origin) else { throw Failure.invalid }
        return API(Site(endpoint:url,token:token,root:folder,writable:writable))
    }
    func browse(_ path:String) async throws {
        let data = try await filesAPI().list(path)
        files = data; folder = path
    }
    func download(_ entry:Entry,to url:URL) async throws {
        let api = try filesAPI()
        let info = try await api.get(child(folder,entry.name))
        try await api.download(info,to:url)
        notice = "已下载 "+entry.name
    }
}

@MainActor final class AdminDraft:ObservableObject, Identifiable {
    let kind:AdminTab
    let original:Record
    let registry:[String:Record]
    @Published var values = [String:String]()
    @Published var driver = ""
    @Published var fields = [Record]()
    @Published var permissions = 0
    var extras = Record()
    static let rights = ["查看隐藏文件","免密访问","离线下载","新建与上传","重命名","移动","复制","删除","WebDAV 读取","WebDAV 写入","FTP 读取","FTP 写入","读取压缩包","解压","分享","自定义分享 ID"]
    init(_ kind:AdminTab,_ item:Record,_ registry:[String:Record]) throws {
        self.kind = kind; original = item; self.registry = registry
        switch kind {
        case .storage:
            if !item.str("addition").isEmpty {
                guard let data = try JSONSerialization.jsonObject(with:Data(item.str("addition").utf8)) as? Record else { throw Failure.inconsistent }
                extras = data
            }
            choose(item.isEmpty ? "Local" : item.str("driver"))
            return
        case .setting:
            var f = item; f["name"] = item.str("key"); f["default"] = item.str("value"); fields = [f]
        case .user:
            fields = [["name":"username","required":true],["name":"password","required":item.isEmpty],["name":"base_path","default":"/","required":true],["name":"disabled","type":"bool"]]
            permissions = item.num("permission")
        case .meta:
            fields = ["path","password","p_sub","write","w_sub","hide","h_sub","readme","r_sub","header","header_sub"].map { key in
                ["name":key,"type":key.hasSuffix("_sub") || key == "write" ? "bool" : (["readme","header","hide"].contains(key) ? "text":"string"),"required":key == "path"] as Record
            }
        }
        populate()
    }
    func choose(_ name:String) {
        driver = name
        let info = registry[name] ?? [:]
        fields = info.rows("common") + info.rows("additional")
        populate()
        if name == "Local" && original.isEmpty { values["root_folder_path"] = "" }
    }
    func populate() {
        values = [:]
        for field in fields {
            let key = field.str("name")
            let value = kind == .setting ? nil : (extras[key] ?? original[key])
            if let bool = value as? Bool, field.str("type") == "bool" { values[key] = String(bool) }
            else if let value, !(value is NSNull) { values[key] = String(describing:value) }
            else { values[key] = field.str("default") }
        }
    }
    func payload() throws -> Record {
        var result = original, addition = extras
        let keys = Set(registry[driver]?.rows("additional").map{$0.str("name")} ?? [])
        if kind == .storage {
            guard !fields.isEmpty,values["mount_path"]?.hasPrefix("/") == true else { throw AdminIssue("请选择驱动，并填写以 / 开头的挂载路径。") }
            if driver == "Local" && (values["root_folder_path"] ?? "").isEmpty { throw AdminIssue("请选择要挂载的本地目录。") }
            result["driver"] = driver
            result.removeValue(forKey:"mount_details")
        }
        if kind == .user { result["permission"] = permissions }
        for field in fields {
            let key = field.str("name"), type = field.str("type"), value = values[key] ?? ""
            var encoded:Any = value
            if type == "bool" { encoded = value == "true" }
            else if ["number","int","int64","uint","uint64","int32","uint32"].contains(type) {
                guard let n = Int(value.isEmpty ? "0" : value) else { throw AdminIssue(key+" 需要整数。") }
                encoded = n
            } else if field.yes("required") && value.isEmpty { throw AdminIssue("请填写 "+(labels[key] ?? key)) }
            if kind == .setting { result["value"] = type == "bool" ? String(value == "true") : value }
            else if keys.contains(key) { addition[key] = encoded }
            else { result[key] = encoded }
        }
        if kind == .storage { result["addition"] = String(decoding:try JSONSerialization.data(withJSONObject:addition),as:UTF8.self) }
        return result
    }
}

struct AdminEditor:View {
    @ObservedObject var admin:NativeAdmin
    @ObservedObject var form:AdminDraft
    func binding(_ key:String)->Binding<String> {
        Binding(get:{ form.values[key] ?? "" },set:{ form.values[key] = $0 })
    }
    @ViewBuilder func field(_ spec:Record)->some View {
        let key = spec.str("name")
        let title = (labels[key] ?? key) + (spec.yes("required") ? " *" : "")
        let value = binding(key)
        let options = spec.str("options").split(separator:",").map(String.init)
        VStack(alignment:.leading,spacing:5) {
            if spec.str("type") == "bool" {
                Toggle(title,isOn:Binding(get:{value.wrappedValue == "true"},set:{value.wrappedValue = String($0)}))
            } else if sensitive(key) || spec.str("type") == "password" {
                SecureField(title,text:value,prompt:Text(key == "password" && form.kind == .user && !form.original.isEmpty ? "留空保留原密码" : ""))
            } else if spec.str("type") == "select" && !options.isEmpty {
                Picker(title,selection:value) {
                    Text("未选择").tag("")
                    if !value.wrappedValue.isEmpty && !options.contains(value.wrappedValue) { Text(value.wrappedValue).tag(value.wrappedValue) }
                    ForEach(options,id:\.self) { Text($0).tag($0) }
                }
            } else if spec.str("type") == "text" {
                Text(title).font(.headline)
                TextEditor(text:value).frame(minHeight:75).font(.body)
            } else {
                HStack {
                    TextField(title,text:value,prompt:Text(key == "mount_path" ? "/我的网盘" : ""))
                    if key == "root_folder_path" && form.driver == "Local" {
                        Button("选择文件夹…") {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true; p.canChooseFiles = false
                            if p.runModal() == .OK, let url = p.url { value.wrappedValue = url.path }
                        }
                    }
                }
            }
            if !spec.str("help").isEmpty { Text(spec.str("help")).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
    }
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Text((form.original.isEmpty ? "添加" : "编辑")+form.kind.rawValue).font(.title2.bold())
                Spacer()
                Button("取消") { admin.draft = nil; admin.problem = "" }.keyboardShortcut(.cancelAction)
                Button("保存") { admin.run { try await admin.save(form) } }.keyboardShortcut(.defaultAction)
            }.padding(18)
            if !admin.problem.isEmpty { Text(admin.problem).foregroundStyle(.red).padding(8) }
            Form {
                if form.kind == .storage {
                    Section("存储驱动") {
                        Picker("驱动",selection:Binding(get:{form.driver},set:{form.choose($0)})) {
                            ForEach(form.registry.keys.sorted(),id:\.self) { Text($0).tag($0) }
                        }.disabled(!form.original.isEmpty)
                        if form.driver == "Local" { Text("仅选择准备共享的目录。访问权限由 OpenList 账号和目录规则决定。").foregroundStyle(.secondary) }
                    }
                }
                Section("配置") {
                    ForEach(Array(form.fields.indices),id:\.self) { index in
                        if index < form.fields.count { field(form.fields[index]) }
                    }
                }
                if form.kind == .user {
                    Section("权限") {
                        ForEach(AdminDraft.rights.indices,id:\.self) { i in
                            Toggle(AdminDraft.rights[i],isOn:Binding(get:{ form.permissions & (1 << i) != 0 },set:{ on in
                                if on { form.permissions |= 1 << i } else { form.permissions &= ~(1 << i) }
                            }))
                        }
                    }
                }
            }.formStyle(.grouped)
        }.frame(width:620,height:540).disabled(admin.busy).interactiveDismissDisabled()
    }
}

struct WorkspacePane:View {
    @ObservedObject var admin:NativeAdmin
    let page:Int
    func refresh() {
        admin.run {
            if page == 5 { try await admin.browse(admin.folder) }
            else { try await admin.reload() }
        }
    }
    var body:some View {
        VStack(spacing:0) {
            if admin.signedIn {
                HStack(spacing:12) {
                    if page == 4 {
                        Picker("管理",selection:Binding(get:{admin.tab},set:{ newTab in
                            admin.tab = newTab; admin.rows = []; admin.search = ""; refresh()
                        })) {
                            ForEach(AdminTab.allCases,id:\.self) { Text($0.rawValue).tag($0) }
                        }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:380)
                    } else {
                        Button { admin.run { try await admin.browse((admin.folder as NSString).deletingLastPathComponent) } } label:{ Image(systemName:"arrow.up") }.disabled(admin.folder == "/")
                        Text(admin.folder).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    Spacer()
                    if admin.busy { ProgressView().controlSize(.small) }
                    Button { refresh() } label: { Image(systemName:"arrow.clockwise") }.keyboardShortcut("r").help("刷新")
                    Button("退出登录") { admin.run { _ = try? await admin.call("auth/logout"); admin.clear() } }
                }.padding(16)
                Divider()
                if page == 4 { management } else { fileList }
            } else {
                Spacer()
                VStack(spacing:14) {
                    Image(systemName:"person.crop.circle").font(.system(size:42)).foregroundStyle(.blue)
                    Text("登录本机 OpenList").font(.title2.bold())
                    Text(admin.origin).foregroundStyle(.secondary)
                    TextField("管理员账号",text:$admin.name)
                    SecureField("密码",text:$admin.password)
                    TextField("两步验证码（如已启用）",text:$admin.otp)
                    Button("登录") { admin.run {
                        try await admin.login()
                        if page == 4 { try await admin.reload() } else { try await admin.browse("/") }
                    } }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(admin.password.isEmpty || admin.name.isEmpty)
                    Text("忘记密码可在停机后前往「配置与备份」重置。").font(.callout).foregroundStyle(.secondary)
                }.frame(width:340).textFieldStyle(.roundedBorder).controlSize(.large)
                Spacer()
            }
            if !admin.problem.isEmpty || !admin.notice.isEmpty {
                Text(admin.problem.isEmpty ? admin.notice : admin.problem).foregroundStyle(admin.problem.isEmpty ? Color.secondary : .red).padding(12).textSelection(.enabled)
            }
        }.disabled(admin.busy)
        .task(id:page) { if admin.signedIn { refresh() } }
        .sheet(item:$admin.draft) { item in AdminEditor(admin:admin,form:item) }
        .confirmationDialog("确认移除「"+(admin.pending?.str(admin.tab.key) ?? "")+"」？",isPresented:Binding(get:{admin.pending != nil},set:{ if !$0 {admin.pending = nil} }),titleVisibility:.visible,presenting:admin.pending) { item in
            Button("移除配置",role:.destructive) { admin.run { try await admin.change(item,action:"delete") } }
        }
    }
    var filtered:[Record] {
        admin.rows.filter { item in
            let key = item.str(admin.tab.key)
            if admin.search.isEmpty { return admin.tab != .setting || item.num("group") == admin.group }
            return [key,labels[key] ?? "",item.str("driver")].joined().localizedCaseInsensitiveContains(admin.search)
        }
    }
    var management:some View {
        VStack(spacing:0) {
            HStack {
                if admin.tab == .setting {
                    Picker("分组",selection:$admin.group) {
                        ForEach(Array(Set(admin.rows.map{$0.num("group")})).sorted(),id:\.self) { i in
                            Text(groupNames.indices.contains(i) ? groupNames[i] : "其他 \(i)").tag(i)
                        }
                    }.frame(width:165).disabled(!admin.search.isEmpty)
                }
                TextField("搜索"+admin.tab.rawValue,text:$admin.search).textFieldStyle(.roundedBorder).frame(maxWidth:245)
                Spacer()
                if admin.tab != .setting {
                    Button { admin.run { try await admin.edit() } } label: { Label("添加"+admin.tab.rawValue,systemImage:"plus") }.buttonStyle(.borderedProminent)
                }
            }.padding(16)
            let items = filtered
            if items.isEmpty {
                ContentUnavailableView(admin.busy ? "载入中" : "没有匹配的"+admin.tab.rawValue,systemImage:"tray",description:Text(admin.tab == .storage ? "点击「添加存储」选择本地目录或网盘驱动。" : "可尝试其他分组或搜索词。"))
            } else {
                List(items.indices,id:\.self) { index in row(items[index]) }.listStyle(.inset)
            }
        }
    }
    func subtitle(_ item:Record)->String {
        switch admin.tab {
        case .storage: return item.str("driver")+"  ·  "+(item.yes("disabled") ? "已停用" : item.str("status") == "work" ? "运行中" : "请检查驱动状态")
        case .setting: return sensitive(item.str("key")) || item.str("type") == "password" ? "••••••" : String(item.str("value").prefix(100))
        case .user: return (item.num("role") == 2 ? "管理员" : item.num("role") == 1 ? "访客" : "普通用户")+"  ·  "+item.str("base_path")+(item.yes("disabled") ? "  ·  已停用" : "")
        case .meta: return item.str("password").isEmpty ? "目录规则" : "密码保护"
        }
    }
    func row(_ item:Record)->some View {
        let key = item.str(admin.tab.key)
        return HStack(spacing:12) {
            Image(systemName:admin.tab == .storage ? "externaldrive" : admin.tab == .user ? "person" : admin.tab == .meta ? "folder" : "slider.horizontal.3")
                .foregroundStyle(.blue).frame(width:24)
            VStack(alignment:.leading,spacing:4) {
                Text(admin.tab == .setting ? labels[key] ?? key : key).font(.headline)
                Text(subtitle(item)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if admin.tab == .storage {
                Button(item.yes("disabled") ? "启用":"停用") { admin.run { try await admin.change(item,action:item.yes("disabled") ? "enable":"disable") } }
            }
            if admin.tab == .user && item.num("role") == 2 {
                Text("管理员").foregroundStyle(.secondary)
            } else if item.num("flag") != 2 {
                Button("编辑") { admin.run { try await admin.edit(item) } }
                if admin.tab != .setting && item.num("role") == 0 {
                    Button { admin.pending = item } label: { Image(systemName:"trash") }.help("移除")
                }
            }
        }.buttonStyle(.bordered).padding(.vertical,6)
    }
    var fileList:some View {
        VStack {
            if admin.files.isEmpty { ContentUnavailableView("此目录暂无文件",systemImage:"folder") }
            else {
                List(admin.files,id:\.name) { entry in
                    HStack {
                        Image(systemName:entry.is_dir ? "folder.fill":"doc").foregroundStyle(.blue)
                        Text(entry.name)
                        Spacer()
                        if !entry.is_dir { Text(ByteCountFormatter.string(fromByteCount:entry.size,countStyle:.file)).foregroundStyle(.secondary) }
                        Button(entry.is_dir ? "打开" : "下载…") {
                            if entry.is_dir { admin.run { try await admin.browse(child(admin.folder,entry.name)) } }
                            else {
                                let panel = NSSavePanel(); panel.nameFieldStringValue = entry.name
                                if panel.runModal() == .OK,let url = panel.url { admin.run { try await admin.download(entry,to:url) } }
                            }
                        }
                    }.padding(.vertical,5)
                }
            }
            HStack {
                Text("\(admin.files.count) 项").foregroundStyle(.secondary)
                Spacer()
                Button("上传新文件…") {
                    let panel = NSOpenPanel()
                    if panel.runModal() == .OK,let file = panel.url {
                        admin.run {
                            _ = try await admin.filesAPI(true).put(file,name:file.lastPathComponent,replacing:nil)
                            try await admin.browse(admin.folder)
                            admin.notice = "已上传并回读校验"
                        }
                    }
                }.disabled(admin.folder == "/")
            }.padding(12)
        }
    }
}
