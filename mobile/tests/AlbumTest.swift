import Foundation

@main struct AlbumTest {
    static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let outside = DriveWindowLayout(width: 340, height: 800, tablet: false)
        let inside = DriveWindowLayout(width: 790, height: 680, tablet: false)
        let mini = DriveWindowLayout(width: 1024, height: 744, tablet: true)
        precondition(!outside.sidebar && outside.photoDensity == 3 && !outside.inlineInspector)
        precondition(inside.sidebar && inside.inlineInspector && mini.sidebar && mini.inspectorWidth <= 328)
        precondition(!DriveWindowLayout(width: 900,height: 432,tablet: false).sidebar)
        precondition(photoRowSize(width:354,density:3,ratios:[0.5,1,2],gap:2) == 100)
        print("Adaptive windows and mixed-orientation row sizes verified")
        let root = "/照片"
        var db = MobileDatabase(testRoot: temp)
        let site = "fixture"
        func file(_ name: String, dir: Bool = false) -> Entry {
            Entry(name: name, is_dir: dir, size: 240, modified: "2026-12-15T01:21:33Z", sign:"fixture", folder:root)
        }
        let run = try await db.beginAlbum(site:site, root:root, refresh:false)
        let job = try await db.nextAlbum(run)!
        let page1 = (0..<35).map { file("20260101_\($0).jpg") }
        try await db.commitAlbum(job, site:site,root:root,batch: Page(content:page1,total:37))
        db = MobileDatabase(testRoot:temp)
        let listing = await db.loadDirectory(siteID:site,path:root)
        precondition(listing == page1, "browser must read the same media page after restart")
        let foreign = await db.loadDirectory(siteID:"other",path:root)
        precondition(foreign == nil)
        let mixed = [file("folder",dir:true),page1[2],file("note.txt"),page1[0]]
        await db.saveDirectory(siteID:site,path:root,entries:mixed)
        let restored = await db.loadDirectory(siteID:site,path:root)
        precondition(restored == mixed, "directory order, signatures and non-media must survive")
        print("Shared gallery and file listings verified after restart")
        let resumed = try await db.beginAlbum(site:site,root:root,refresh:false)
        let second = try await db.nextAlbum(resumed)!
        precondition(second.page == 2 && second.received == 35 && resumed == run)
        do {
            try await db.commitAlbum(second,site:site,root:root,batch:Page(content:page1,total:37))
            fatalError("failed to detect duplicate page")
        } catch is DriveError {}
        try await db.commitAlbum(second,site:site,root:root,batch:Page(content:[file("20260101_1.mov"),file("other",dir:true)],total:37))
        let child = try await db.nextAlbum(run)!
        precondition(child.path == root + "/other")
        var movie = file("holiday.MKV")
        movie.folder = child.path
        try await db.commitAlbum(child, site:site,root:root,batch:Page(content:[movie],total:1))
        let before = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(before.count == 36 && before.contains(where: { $0.isLivePhoto }) && before.contains(where: { $0.isVideo }))
        let newRun = try await db.beginAlbum(site:site,root:root,refresh:true)
        let next = try await db.nextAlbum(newRun)!
        try await db.commitAlbum(next,site:site,root:root,batch:Page(content:page1,total:36))
        let interrupted = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(interrupted.count == 36, "must keep old records on interrupted refresh")
        let last = try await db.nextAlbum(newRun)!
        try await db.commitAlbum(last,site:site,root:root,batch:Page(content:[file("other.txt")],total:36))
        let completed = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(completed.count == 35 && !completed.contains(where: { $0.isLivePhoto }))
        for ext in ["avi","wmv","webm","ts","m2ts","mpg","flv","mov","mkv","mp4"] {
            precondition(file("video."+ext).video)
        }
        let manyRun = try await db.beginAlbum(site:site,root:root,refresh:true)
        for page in 0..<500 {
            let job = try await db.nextAlbum(manyRun)!
            let rows = (0..<100).map { file("IMG_20260101_\(page)_\($0).jpg") }
            try await db.commitAlbum(job,site:site,root:root,batch:Page(content:rows,total:50000))
            if page == 29 { db = MobileDatabase(testRoot: temp) }
        }
        let large = await db.loadPhotos(siteID:site,sourcePath:root)
        precondition(large.count == 50000)
        print("50000 items persisted, resumed at 31 and reopened without limit")
        print("SQLite: 35-row resume, repeated-page rollback, cross-page pairing and retained snapshots passed")
    }
}
