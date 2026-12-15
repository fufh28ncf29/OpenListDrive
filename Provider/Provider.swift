import Foundation
import FileProvider
import UniformTypeIdentifiers

typealias ID = NSFileProviderItemIdentifier
typealias Version = NSFileProviderItemVersion

// Extension-private index. Never discard bindings just because a list failed.
final class Index {
    private let file: URL
    private var paths: [String:String]
    private let lock = NSLock()

    init(_ domain: NSFileProviderDomain, storage: URL? = nil) throws {
        let directory = try storage ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        guard let uuid = UUID(uuidString: domain.identifier.rawValue) else { throw Failure.invalid }
        file = directory.appendingPathComponent(uuid.uuidString + ".json")
        paths = FileManager.default.fileExists(atPath: file.path)
            ? try JSONDecoder().decode([String:String].self, from: Data(contentsOf: file)) : [:]
    }

    func path(_ id: ID) throws -> String {
        if id == .rootContainer { return "/" }
        lock.lock()
        defer { lock.unlock() }
        guard let path = paths.first(where: { $0.value == id.rawValue })?.key
        else { throw NSFileProviderError(.noSuchItem) }
        return path
    }

    func ids(_ names: [String], retiring old: String? = nil) throws -> [ID] {
        lock.lock()
        defer { lock.unlock() }
        var next = paths
        let previous = old.flatMap { next.removeValue(forKey: $0) }
        let ids = names.map { path -> ID in
            if path == "/" { return .rootContainer }
            let value = previous ?? next[path] ?? UUID().uuidString
            next[path] = value
            return ID(value)
        }
        if next != paths {
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            paths = next
        }
        return ids
    }
}

final class Item: NSObject, NSFileProviderItem {
    let itemIdentifier: ID
    let parentItemIdentifier: ID
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let itemVersion: Version
    let capabilities: NSFileProviderItemCapabilities

    init(_ entry: Entry?, id: ID, parent: ID, writable: Bool) {
        itemIdentifier = id
        parentItemIdentifier = parent
        filename = entry?.name ?? "OpenList Drive"
        let folder = entry?.is_dir ?? true
        contentType = folder ? .folder : (UTType(filenameExtension: (filename as NSString).pathExtension) ?? .data)
        documentSize = folder ? nil : entry.map { NSNumber(value: $0.size) }
        itemVersion = Version(contentVersion: entry?.stamp ?? Data([1]), metadataVersion: Data(filename.utf8))
        if folder {
            capabilities = writable && id == .rootContainer ? [.allowsContentEnumerating,.allowsAddingSubItems] : [.allowsContentEnumerating]
        } else {
            capabilities = writable && parent == .rootContainer
                ? [.allowsReading,.allowsWriting,.allowsRenaming,.allowsDeleting] : [.allowsReading]
        }
    }
}

final class Space {
    let api: API
    let index: Index
    let manager: NSFileProviderManager
    init(_ domain: NSFileProviderDomain) throws {
        api = API(try Site.load(domain.identifier.rawValue))
        index = try Index(domain)
        guard let manager = NSFileProviderManager(for: domain) else { throw Failure.invalid }
        self.manager = manager
    }

    func remote(_ path: String) -> String {
        if path == "/" { return api.site.root }
        return api.site.root == "/" ? path : api.site.root + path
    }

    func item(_ id: ID) async throws -> (Item,Entry?) {
        let path = try index.path(id)
        let parent = try index.ids([(path as NSString).deletingLastPathComponent])[0]
        let entry = path == "/" ? nil : try await api.get(remote(path))
        return (Item(entry, id:id, parent:parent, writable:api.site.writable),entry)
    }

    func result(_ entry: Entry, old: String? = nil) throws -> Item {
        let id = try index.ids([child("/",entry.name)], retiring:old)[0]
        return Item(entry, id:id, parent:.rootContainer, writable:true)
    }
}

final class Enumerator: NSObject, NSFileProviderEnumerator {
    let space: Space
    let id: ID
    private var task: Task<Void,Never>?
    init(_ space: Space, _ id: ID) { self.space = space; self.id = id }
    func invalidate() { task?.cancel() }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        task = Task {
            do {
                let parent: ID = id == .workingSet ? .rootContainer : id
                let path = try space.index.path(parent)
                let entries = try await space.api.list(space.remote(path))
                let ids = try space.index.ids(entries.map { try child(path,$0.name) })
                try Task.checkCancellation()
                observer.didEnumerate(zip(entries,ids).map {
                    Item($0, id:$1, parent:parent, writable:space.api.site.writable)
                })
                observer.finishEnumerating(upTo:nil)
            } catch { observer.finishEnumeratingWithError(error) }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(NSFileProviderSyncAnchor(Data([1])))
    }
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
    }
}

final class Provider: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain
    private let lock = NSLock()
    private var cached: Space?
    private var writing = false

    required init(domain: NSFileProviderDomain) { self.domain = domain }
    func invalidate() {}

    private func space() throws -> Space {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let space = try Space(domain)
        cached = space
        return space
    }

    func enumerator(for containerItemIdentifier: ID, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        try Enumerator(space(),containerItemIdentifier)
    }

    private func perform(write: Bool = false, failed: @escaping (Error) -> Void,
                         operation: @escaping (Space) async throws -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        if write {
            lock.lock()
            let busy = writing
            writing = true
            lock.unlock()
            if busy {
                failed(Failure.inconsistent)
                return progress
            }
        }
        let task = Task {
            defer {
                if write { lock.withLock { writing = false } }
                progress.completedUnitCount = 1
            }
            do {
                try Task.checkCancellation()
                try await operation(space())
            } catch { failed(error) }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func item(for identifier: ID, request: NSFileProviderRequest,
              completionHandler done: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        perform(failed: { done(nil,$0) }) { space in
            done(try await space.item(identifier).0,nil)
        }
    }

    func fetchContents(for itemIdentifier: ID, version requestedVersion: Version?,
                       request: NSFileProviderRequest,
                       completionHandler done: @escaping (URL?,NSFileProviderItem?,Error?) -> Void) -> Progress {
        perform(failed: { done(nil,nil,$0) }) { space in
            let (item,entry) = try await space.item(itemIdentifier)
            guard let entry, !entry.is_dir, requestedVersion == nil || requestedVersion == item.itemVersion
            else { throw Failure.inconsistent }
            let destination = try space.manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
            try await space.api.download(entry,to:destination)
            done(destination,item,nil)
        }
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields,
                    contents url: URL?, options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler done: @escaping (NSFileProviderItem?,NSFileProviderItemFields,Bool,Error?) -> Void) -> Progress {
        perform(write:true, failed: { done(nil,fields,false,$0) }) { space in
            guard itemTemplate.parentItemIdentifier == .rootContainer, let url,
                  !options.contains(.mayAlreadyExist), itemTemplate.contentType != .folder else { throw Failure.unsupported }
            let entry = try await space.api.put(url,name:itemTemplate.filename,replacing:nil)
            done(try space.result(entry),[],false,nil)
        }
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: Version,
                    changedFields fields: NSFileProviderItemFields, contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler done: @escaping (NSFileProviderItem?,NSFileProviderItemFields,Bool,Error?) -> Void) -> Progress {
        perform(write:true, failed: { done(nil,fields,false,$0) }) { space in
            let old = try space.index.path(item.itemIdentifier)
            let name = (old as NSString).lastPathComponent
            guard old == "/" + name, item.parentItemIdentifier == .rootContainer,
                  version.metadataVersion == Data(name.utf8), !fields.contains(.parentItemIdentifier)
            else { throw Failure.unsupported }
            if fields.contains(.contents), let newContents, name == item.filename {
                let entry = try await space.api.put(newContents,name:name,replacing:version.contentVersion)
                done(try space.result(entry),[],false,nil)
            } else if fields.contains(.filename), !fields.contains(.contents) {
                let entry = try await space.api.rename(name,to:item.filename,base:version.contentVersion)
                done(try space.result(entry,old:old),[],false,nil)
            } else { throw Failure.unsupported }
        }
    }

    func deleteItem(identifier: ID, baseVersion version: Version, options: NSFileProviderDeleteItemOptions,
                    request: NSFileProviderRequest, completionHandler done: @escaping (Error?) -> Void) -> Progress {
        perform(write:true, failed:done) { space in
            let path = try space.index.path(identifier)
            let name = (path as NSString).lastPathComponent
            guard path == "/" + name, version.metadataVersion == Data(name.utf8) else { throw Failure.unsupported }
            try await space.api.remove(name,base:version.contentVersion)
            _ = try space.index.ids([],retiring:path)
            done(nil)
        }
    }
}
