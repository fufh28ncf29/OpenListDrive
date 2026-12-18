import Foundation

struct Entry: Decodable, Identifiable, Hashable {
    let name: String
    let is_dir: Bool
    let size: Int64
    let modified: String?
    let sign: String?
    var thumb: String? = nil
    var folder = "/"
    enum CodingKeys: CodingKey { case name, is_dir, size, modified, sign, thumb }
    var id: String { (folder == "/" ? "" : folder) + "/" + name }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var video: Bool { ["mov","mp4","m4v","webm","mkv","3gp"].contains(ext) }
    var photo: Bool { ["jpg","jpeg","heif","heic","png","webp","gif","avif","tif","tiff","dng"].contains(ext) }
    var stem: String { (id as NSString).deletingPathExtension.lowercased() }
    var day: String {
        if let m = name.firstMatch(of: /(?:^|[^0-9])((?:19|20)[0-9]{2})[-_.]?([01][0-9])[-_.]?([0-3][0-9])(?:[^0-9]|$)/),
           let month = Int(m.2), (1...12).contains(month), let day = Int(m.3), (1...31).contains(day) {
            return "\(m.1)-\(m.2)-\(m.3)"
        }
        return String(modified?.prefix(10) ?? "未知日期")
    }
    var key: String { "\(id)\n\(size)\n\(modified ?? "")" }
    func thumbnail(_ base: URL) -> URL? {
        guard let thumb, !thumb.isEmpty, let u = URL(string:thumb,relativeTo:base)?.absoluteURL,
              u.host == base.host, u.port == base.port, u.scheme == base.scheme,
              u.user == nil, u.password == nil, u.path.hasPrefix("/d/") else { return nil }
        return u
    }
    func proxy(_ base: URL) -> URL {
        var u = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        u.path = "/p" + id
        u.queryItems = [.init(name:"force",value:"1"),.init(name:"d",value:"1"),.init(name:"sign",value:sign ?? "")]
        u.percentEncodedQuery = u.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B")
        return u.url!
    }
}

struct Page: Decodable {
    var content: [Entry]?
    let total: Int
}
struct Reply: Decodable { let code: Int; let message: String?; let data: Page? }
struct DriveError: LocalizedError {
    let text: String
    init(_ message: String) { text = message }
    var errorDescription: String? { text }
}

struct Drive {
    let base: URL
    let token: String
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpMaximumConnectionsPerHost = 4
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration:c, delegate:LocalOnly(), delegateQueue:nil)
    }()
    func list(_ path: String, page: Int, refresh: Bool = false) async throws -> Page {
        var r = URLRequest(url:base.appendingPathComponent("api/fs/list"))
        r.httpMethod = "POST"
        r.setValue(token,forHTTPHeaderField:"Authorization")
        r.setValue("application/json",forHTTPHeaderField:"Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject:["path":path,"page":page,"per_page":100,"refresh":refresh,"password":""])
        let (bytes,_) = try await Self.session.data(for:r)
        let res = try JSONDecoder().decode(Reply.self,from:bytes)
        guard res.code == 200, var page = res.data else { throw DriveError(res.message ?? "目录读取失败") }
        var items = page.content ?? []
        for i in items.indices { items[i].folder = path }
        page.content = items.filter { !$0.name.isEmpty && ![".",".."].contains($0.name) && !$0.name.contains("/") }
        return page
    }
}

final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Each scan step commits one directory page. Do not mistake an interrupted scan for a deletion.
struct Cursor {
    var queue: [String]
    var seen: Set<String>
    var page = 1
    var photos = [String:Entry]()
    var movies = [String:Entry]()
    var count = 0
    init(root: String) { queue = [root]; seen = [root] }
    mutating func accept(_ batch: Page) {
        guard !queue.isEmpty else { return }
        let items = batch.content ?? []
        for item in items {
            if item.is_dir {
                if !item.name.hasPrefix("."), !item.name.hasPrefix("@"), seen.insert(item.id).inserted {
                    queue.append(item.id)
                }
            } else if item.video || item.photo {
                photos[item.id] = item
                if item.ext == "mov" && (1...18*1024*1024).contains(item.size) { movies[item.stem] = item }
            }
        }
        count += items.count
        if items.isEmpty || page * 100 >= batch.total { queue.removeFirst(); page = 1 }
        else { page += 1 }
    }
    var sections: [(String,[Entry])] {
        let paired = Set(photos.values.compactMap { $0.photo ? movies[$0.stem]?.id : nil })
        let groups = Dictionary(grouping:photos.values.filter { !paired.contains($0.id) }, by:\.day)
        return groups.keys.sorted(by:>).map { day in
            (day,groups[day]!.sorted { ($0.modified ?? "",$0.id) > ($1.modified ?? "",$1.id) })
        }
    }
}
