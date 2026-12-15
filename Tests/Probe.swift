import Foundation
import FileProvider

@main
struct Probe {
    static func main() async throws {
        for invalid in [".", "..", "/", "a/b", "", "a\\b", "\0"] {
            precondition((try? child("/", invalid)) == nil)
        }
        for invalid in ["http://example.com", "https://user:pass@example.com","http://127.0.0.1.example.com"] {
            precondition((try? validated(URL(string:invalid)!)) == nil)
        }
        let domain = NSFileProviderDomain(identifier:.init(UUID().uuidString),displayName:"Index test")
        let directory = FileManager.default.temporaryDirectory
        let index = try Index(domain, storage:directory)
        let first = try index.ids(["/云 文件"])[0]
        let renamed = try index.ids(["/changed"],retiring:"/云 文件")[0]
        let path = try Index(domain, storage:directory).path(first)
        precondition(renamed == first && path == "/changed")
        _ = try index.ids([],retiring:path)
        precondition((try? index.path(first)) == nil)
        try FileManager.default.removeItem(at:directory.appendingPathComponent(domain.identifier.rawValue+".json"))
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:local) }
        try Data("abc".utf8).write(to:local)
        let hash = try digest(local)
        precondition(hash == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        print("PASS path, URL, index persistence, rename, retirement, SHA-256")
        let env = ProcessInfo.processInfo.environment
        guard let address = env["DRIVE_URL"], let url = URL(string:address),
              let token = env["DRIVE_TOKEN"], !token.isEmpty else {
            print("SKIP real OpenList: DRIVE_URL and DRIVE_TOKEN required")
            return
        }
        let root = try (env["DRIVE_ROOT"] ?? "/").split(separator:"/").reduce("/") { try child($0,String($1)) }
        let api = API(Site(endpoint:url,token:token,root:root,writable:false))
        _ = try await api.account()
        print("PASS auth, list:",try await api.list(root).count)
        guard env["DRIVE_WRITE"] == "1" else { return }
        let folder = try child(root,UUID().uuidString)
        let test = API(Site(endpoint:url,token:token,root:folder,writable:true))
        print("Test directory",folder)
        try await test.createSpace()
        let file = try await test.put(local,name:"云 #1.txt",replacing:nil)
        try Data("changed".utf8).write(to:local)
        let updated = try await test.put(local,name:file.name,replacing:file.stamp)
        let renamedFile = try await test.rename(file.name,to:"renamed.txt",base:updated.stamp)
        try await test.remove(renamedFile.name,base:renamedFile.stamp)
        print("PASS real upload, download, hash, edit, rename and delete")
    }
}
