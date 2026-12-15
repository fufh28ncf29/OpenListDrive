import SwiftUI
import FileProvider

@main
struct Drive: App {
    var body: some Scene {
        Window("OpenList Drive", id: "main") { Connection() }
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
