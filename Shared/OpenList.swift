import Foundation
import FileProvider
import CryptoKit
import Security

enum Failure: LocalizedError {
    case invalid, inconsistent, unsupported, server(Int), keychain(OSStatus)
    var errorDescription: String? {
        switch self {
        case .invalid: return "请检查 HTTPS 地址、本机地址或文件名"
        case .inconsistent: return "无法确认远端版本或文件内容，请检查服务器"
        case .unsupported: return "验证空间不支持此操作"
        case .server(let code): return "OpenList 请求失败 (\(code))"
        case .keychain(let code): return "钥匙串错误 (\(code))"
        }
    }
}

func child(_ parent: String, _ name: String) throws -> String {
    guard !["", ".", ".."].contains(name), !name.contains("/"),
          !name.contains("\0"), !name.contains("\\") else { throw Failure.invalid }
    return (parent == "/" ? "" : parent) + "/" + name
}

func validated(_ url: URL) throws -> URL {
    guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
          url.query == nil, url.fragment == nil,
          url.scheme == "https" || (url.scheme == "http" && host == "127.0.0.1")
    else { throw Failure.invalid }
    return url
}

struct Site: Codable {
    let endpoint: URL
    let token: String
    let root: String
    let writable: Bool

    static func query(_ id: String) throws -> [String:Any] {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "DriveGroup") as? String,
              !group.contains("$") else { throw Failure.invalid }
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccessGroup as String: group,
                kSecUseDataProtectionKeychain as String: true,
                kSecAttrService as String: "Drive.Site", kSecAttrAccount as String: id]
    }

    func save(_ id: String) throws {
        var q = try Self.query(id)
        q[kSecValueData as String] = try JSONEncoder().encode(self)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        if status != 0 { throw Failure.keychain(status) }
    }

    static func load(_ id: String) throws -> Site {
        var q = try query(id)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == 0, let data = result as? Data
        else { throw NSFileProviderError(.notAuthenticated) }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

struct Entry: Decodable {
    let name: String
    let size: Int64
    let modified: String
    let is_dir: Bool
    let raw_url: String?
    let thumb: String?
    let sign: String?
    let created: String?
    let provider: String?
    let type: Int?
    let hash_info: [String:String]?

    var sha: String? {
        hash_info?.first { $0.key.lowercased().replacingOccurrences(of: "-", with: "") == "sha256" }?.value.lowercased()
    }
    var stamp: Data { Data("\(is_dir)|\(size)|\(modified)|\(sha ?? "")".utf8) }
}

func digest(_ file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
        try Task.checkCancellation()
        hash.update(data: chunk)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct Reply: Decodable { let code: Int }
private struct Payload<T: Decodable>: Decodable { let data: T }
private struct Page: Decodable { let content: [Entry]?; let total: Int }
struct Account: Decodable { let permission: Int; let role: Int }

final class API {
    let site: Site
    private let session: URLSession
    init(_ site: Site) {
        self.site = site
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }
    deinit { session.finishTasksAndInvalidate() }

    private func check(_ code: Int) throws {
        if code == 401 { throw NSFileProviderError(.notAuthenticated) }
        guard code == 200 else { throw Failure.server(code) }
    }

    @discardableResult
    private func call(_ route: String, _ body: [String:Any] = [:], file: URL? = nil) async throws -> Data {
        var request = URLRequest(url: try validated(site.endpoint).appendingPathComponent("api/" + route))
        request.setValue(site.token, forHTTPHeaderField: "Authorization")
        let result: (Data, URLResponse)
        if let file, let path = body["path"] as? String {
            request.httpMethod = "PUT"
            request.setValue(path.addingPercentEncoding(withAllowedCharacters: .alphanumerics), forHTTPHeaderField: "File-Path")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            result = try await session.upload(for: request, fromFile: file)
        } else {
            if !body.isEmpty {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            result = try await session.data(for: request)
        }
        try check((result.1 as? HTTPURLResponse)?.statusCode ?? -1)
        try check(JSONDecoder().decode(Reply.self, from: result.0).code)
        return result.0
    }

    func account() async throws -> Account {
        try JSONDecoder().decode(Payload<Account>.self, from: await call("me")).data
    }

    func list(_ path: String) async throws -> [Entry] {
        var entries = [Entry]()
        var names = Set<String>()
        var total: Int?
        for page in 1...1000 {
            let data = try await call("fs/list", ["path":path, "refresh":site.writable, "page":page, "per_page":200])
            let batch = try JSONDecoder().decode(Payload<Page>.self, from: data).data
            guard total == nil || total == batch.total else { throw Failure.inconsistent }
            total = batch.total
            for entry in batch.content ?? [] {
                _ = try child(path, entry.name)
                guard names.insert(entry.name.lowercased()).inserted else { throw Failure.inconsistent }
                entries.append(entry)
            }
            if entries.count == batch.total { return entries }
            guard entries.count < batch.total, batch.content?.isEmpty == false else { throw Failure.inconsistent }
        }
        throw Failure.unsupported
    }

    func firstPage(_ path:String, limit:Int = 32) async throws -> ([Entry],Int) {
        let data = try await call("fs/list", ["path":path,"page":1,"per_page":limit,"refresh":false])
        let page = try JSONDecoder().decode(Payload<Page>.self,from:data).data
        return (Array((page.content ?? []).prefix(limit)),page.total)
    }

    func get(_ path: String) async throws -> Entry {
        try JSONDecoder().decode(Payload<Entry>.self, from: await call("fs/get", ["path":path])).data
    }

    func download(_ entry: Entry, to destination: URL) async throws {
        guard let raw = entry.raw_url, let url = URL(string: raw),
              url.host == site.endpoint.host, url.scheme == site.endpoint.scheme,
              url.port == site.endpoint.port, url.user == nil, url.password == nil
        else { throw Failure.unsupported }
        let (temp, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: temp) }
        try check((response as? HTTPURLResponse)?.statusCode ?? -1)
        let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size.map(Int64.init) == entry.size else { throw Failure.inconsistent }
        if let sha = entry.sha, try digest(temp) != sha { throw Failure.inconsistent }
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    func createSpace() async throws {
        guard site.writable, UUID(uuidString: (site.root as NSString).lastPathComponent) != nil
        else { throw Failure.invalid }
        try await call("fs/mkdir", ["path":site.root])
        guard try await list(site.root).isEmpty else { throw Failure.inconsistent }
    }

    private func checkedPath(_ name: String) throws -> String {
        guard site.writable, site.root != "/" else { throw Failure.unsupported }
        return try child(site.root, name)
    }

    func put(_ file: URL, name: String, replacing base: Data?) async throws -> Entry {
        let path = try checkedPath(name)
        let localHash = try digest(file)
        let current = try await list(site.root).first { $0.name.lowercased() == name.lowercased() }
        guard current?.stamp == base, current?.is_dir != true else { throw Failure.inconsistent }
        try await call("fs/put", ["path":path], file:file)
        let uploaded = try await get(path)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await download(uploaded, to: temp)
        guard try digest(temp) == localHash else { throw Failure.inconsistent }
        return uploaded
    }

    func rename(_ name: String, to target: String, base: Data) async throws -> Entry {
        let source = try checkedPath(name)
        let destination = try checkedPath(target)
        let items = try await list(site.root)
        guard items.first(where: { $0.name == name && !$0.is_dir })?.stamp == base,
              !items.contains(where: { $0.name.lowercased() == target.lowercased() })
        else { throw Failure.inconsistent }
        try await call("fs/rename", ["path":source,"name":target])
        let renamed = try await get(destination)
        guard renamed.stamp == base else { throw Failure.inconsistent }
        return renamed
    }

    func remove(_ name: String, base: Data) async throws {
        _ = try checkedPath(name)
        guard try await list(site.root).first(where: { $0.name == name && !$0.is_dir })?.stamp == base
        else { throw Failure.inconsistent }
        try await call("fs/remove", ["dir":site.root, "names":[name]])
        guard try await !list(site.root).contains(where: { $0.name == name }) else { throw Failure.inconsistent }
    }
}
