import Foundation
import SQLite3
import CryptoKit

private let SQLITE_TRANSIENT_IOS = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct MobileStorageBreakdown: Sendable, Hashable {
    var sqliteIndexBytes: Int64 = 0
    var thumbnailCacheBytes: Int64 = 0
    var tempDownloadsBytes: Int64 = 0
    var openListCoreBytes: Int64 = 0
    var totalBytes: Int64 { sqliteIndexBytes + thumbnailCacheBytes + tempDownloadsBytes + openListCoreBytes }
}

/// Lightweight SQLite3 (WAL mode) metadata store + Bounded LRU Disk Thumbnail Cache for iOS.
/// Persists directory listings and photo EXIF/timeline records (NEVER full plaintext originals!)
/// so cold launches open the timeline instantaneously with strict storage budgets.
actor MobileDatabase {
    static let shared = MobileDatabase()

    private var db: OpaquePointer?
    let dbURL: URL
    let thumbsDir: URL
    let openListDir: URL
    let tempDownloadsDir: URL

    init() {
        let appSupport = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let caches = (try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory

        let dbDir = appSupport.appendingPathComponent("OpenListDrive/Database", isDirectory: true)
        try? FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        self.dbURL = dbDir.appendingPathComponent("mobile.sqlite")
        self.thumbsDir = caches.appendingPathComponent("OpenListDrive/Thumbnails", isDirectory: true)
        self.openListDir = appSupport.appendingPathComponent("OpenList", isDirectory: true)
        self.tempDownloadsDir = FileManager.default.temporaryDirectory.appendingPathComponent("OpenListDriveDownloads", isDirectory: true)

        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
        var priv = dbDir
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? priv.setResourceValues(rv)

        var handle: OpaquePointer?
        if sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let h = handle {
            self.db = h
            Self.exec(h, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 4000;")
            Self.exec(h, """
            CREATE TABLE IF NOT EXISTS dir_cache (
                site_id TEXT NOT NULL,
                dir_path TEXT NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY(site_id, dir_path)
            );
            CREATE TABLE IF NOT EXISTS photo_assets (
                id TEXT PRIMARY KEY,
                site_id TEXT NOT NULL,
                source_path TEXT NOT NULL,
                remote_path TEXT NOT NULL,
                parent_dir TEXT NOT NULL,
                name TEXT NOT NULL,
                size INTEGER NOT NULL,
                is_video INTEGER NOT NULL,
                is_live INTEGER NOT NULL,
                taken_at REAL NOT NULL,
                modified TEXT,
                sign TEXT,
                thumb TEXT,
                paired_video_path TEXT,
                paired_video_sign TEXT,
                is_favorite INTEGER NOT NULL DEFAULT 0,
                exif_json BLOB
            );
            CREATE INDEX IF NOT EXISTS idx_mobile_photos_timeline ON photo_assets(site_id, source_path, taken_at DESC);
            """)
        }
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    // MARK: - Directory Cache

    func saveDirectory(siteID: String, path: String, entries: [Entry]) {
        guard let db, let blob = try? JSONEncoder().encode(entries) else { return }
        let sql = "INSERT INTO dir_cache (site_id, dir_path, payload, updated_at) VALUES (?1,?2,?3,?4) ON CONFLICT(site_id, dir_path) DO UPDATE SET payload=excluded.payload, updated_at=excluded.updated_at;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, siteID, -1, SQLITE_TRANSIENT_IOS)
        sqlite3_bind_text(s, 2, path, -1, SQLITE_TRANSIENT_IOS)
        blob.withUnsafeBytes { raw in
            sqlite3_bind_blob(s, 3, raw.baseAddress, Int32(blob.count), SQLITE_TRANSIENT_IOS)
        }
        sqlite3_bind_double(s, 4, Date().timeIntervalSince1970)
        sqlite3_step(s)
    }

    func loadDirectory(siteID: String, path: String) -> [Entry]? {
        guard let db else { return nil }
        let sql = "SELECT payload FROM dir_cache WHERE site_id=?1 AND dir_path=?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return nil }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, siteID, -1, SQLITE_TRANSIENT_IOS)
        sqlite3_bind_text(s, 2, path, -1, SQLITE_TRANSIENT_IOS)
        guard sqlite3_step(s) == SQLITE_ROW, let ptr = sqlite3_column_blob(s, 0) else { return nil }
        let len = Int(sqlite3_column_bytes(s, 0))
        let data = Data(bytes: ptr, count: len)
        guard var list = try? JSONDecoder().decode([Entry].self, from: data) else { return nil }
        for i in list.indices { list[i].folder = path }
        return list
    }

    // MARK: - Photo Timeline Persistence

    func upsertPhotos(_ records: [PhotoAssetRecord]) {
        guard let db, !records.isEmpty else { return }
        Self.exec(db, "BEGIN IMMEDIATE TRANSACTION;")
        let sql = """
        INSERT INTO photo_assets (
            id, site_id, source_path, remote_path, parent_dir, name, size,
            is_video, is_live, taken_at, modified, sign, thumb,
            paired_video_path, paired_video_sign, is_favorite, exif_json
        ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17)
        ON CONFLICT(id) DO UPDATE SET
            source_path = excluded.source_path,
            size = excluded.size,
            is_video = excluded.is_video,
            is_live = excluded.is_live,
            taken_at = CASE WHEN excluded.taken_at > 0 THEN excluded.taken_at ELSE photo_assets.taken_at END,
            modified = excluded.modified,
            sign = COALESCE(excluded.sign, photo_assets.sign),
            thumb = COALESCE(excluded.thumb, photo_assets.thumb),
            paired_video_path = COALESCE(excluded.paired_video_path, photo_assets.paired_video_path),
            paired_video_sign = COALESCE(excluded.paired_video_sign, photo_assets.paired_video_sign),
            exif_json = COALESCE(excluded.exif_json, photo_assets.exif_json);
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            defer { sqlite3_finalize(s) }
            let encoder = JSONEncoder()
            for r in records {
                sqlite3_reset(s); sqlite3_clear_bindings(s)
                sqlite3_bind_text(s, 1, r.id, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 2, r.siteID, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 3, r.sourcePath, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 4, r.remotePath, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 5, r.parentDir, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_text(s, 6, r.name, -1, SQLITE_TRANSIENT_IOS)
                sqlite3_bind_int64(s, 7, r.size)
                sqlite3_bind_int(s, 8, r.isVideo ? 1 : 0)
                sqlite3_bind_int(s, 9, r.isLivePhoto ? 1 : 0)
                sqlite3_bind_double(s, 10, r.takenAt.timeIntervalSince1970)
                bindOpt(s, 11, r.modified)
                bindOpt(s, 12, r.sign)
                bindOpt(s, 13, r.thumb)
                bindOpt(s, 14, r.pairedVideoPath)
                bindOpt(s, 15, r.pairedVideoSign)
                sqlite3_bind_int(s, 16, r.isFavorite ? 1 : 0)
                if let blob = try? encoder.encode(r.exif) {
                    blob.withUnsafeBytes { raw in sqlite3_bind_blob(s, 17, raw.baseAddress, Int32(blob.count), SQLITE_TRANSIENT_IOS) }
                } else {
                    sqlite3_bind_null(s, 17)
                }
                sqlite3_step(s)
            }
        }
        Self.exec(db, "COMMIT;")
    }

    func updatePhotoExif(id: String, exif: ExifInfo) {
        guard let db, let blob = try? JSONEncoder().encode(exif) else { return }
        let sql = exif.takenAt != nil
            ? "UPDATE photo_assets SET exif_json=?1, taken_at=?2 WHERE id=?3;"
            : "UPDATE photo_assets SET exif_json=?1 WHERE id=?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return }
        defer { sqlite3_finalize(s) }
        blob.withUnsafeBytes { raw in sqlite3_bind_blob(s, 1, raw.baseAddress, Int32(blob.count), SQLITE_TRANSIENT_IOS) }
        if let taken = exif.takenAt {
            sqlite3_bind_double(s, 2, taken.timeIntervalSince1970)
            sqlite3_bind_text(s, 3, id, -1, SQLITE_TRANSIENT_IOS)
        } else {
            sqlite3_bind_text(s, 2, id, -1, SQLITE_TRANSIENT_IOS)
        }
        sqlite3_step(s)
    }

    func loadPhotos(siteID: String, sourcePath: String, limit: Int = 20000) -> [PhotoAssetRecord] {
        guard let db else { return [] }
        let sql = """
        SELECT id, site_id, source_path, remote_path, parent_dir, name, size,
               is_video, is_live, taken_at, modified, sign, thumb,
               paired_video_path, paired_video_sign, is_favorite, exif_json
        FROM photo_assets
        WHERE site_id=?1 AND source_path=?2
        ORDER BY taken_at DESC
        LIMIT ?3;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return [] }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, siteID, -1, SQLITE_TRANSIENT_IOS)
        sqlite3_bind_text(s, 2, sourcePath, -1, SQLITE_TRANSIENT_IOS)
        sqlite3_bind_int(s, 3, Int32(limit))
        let decoder = JSONDecoder()
        var out: [PhotoAssetRecord] = []
        while sqlite3_step(s) == SQLITE_ROW {
            guard let id = readStr(s, 0), let sID = readStr(s, 1), let src = readStr(s, 2),
                  let rPath = readStr(s, 3), let pDir = readStr(s, 4), let name = readStr(s, 5) else { continue }
            var exif = ExifInfo()
            if let ptr = sqlite3_column_blob(s, 16) {
                let len = Int(sqlite3_column_bytes(s, 16))
                if let decoded = try? decoder.decode(ExifInfo.self, from: Data(bytes: ptr, count: len)) {
                    exif = decoded
                }
            }
            out.append(PhotoAssetRecord(
                id: id,
                siteID: sID,
                sourcePath: src,
                remotePath: rPath,
                parentDir: pDir,
                name: name,
                size: sqlite3_column_int64(s, 6),
                isVideo: sqlite3_column_int(s, 7) != 0,
                isLivePhoto: sqlite3_column_int(s, 8) != 0,
                takenAt: Date(timeIntervalSince1970: sqlite3_column_double(s, 9)),
                modified: readStr(s, 10),
                sign: readStr(s, 11),
                thumb: readStr(s, 12),
                pairedVideoPath: readStr(s, 13),
                pairedVideoSign: readStr(s, 14),
                isFavorite: sqlite3_column_int(s, 15) != 0,
                exif: exif
            ))
        }
        return out
    }

    func toggleFavorite(id: String) -> Bool {
        guard let db else { return false }
        var current = false
        var sel: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT is_favorite FROM photo_assets WHERE id=?1;", -1, &sel, nil) == SQLITE_OK, let s = sel {
            sqlite3_bind_text(s, 1, id, -1, SQLITE_TRANSIENT_IOS)
            if sqlite3_step(s) == SQLITE_ROW { current = sqlite3_column_int(s, 0) != 0 }
            sqlite3_finalize(s)
        }
        let next = !current
        var upd: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE photo_assets SET is_favorite=?1 WHERE id=?2;", -1, &upd, nil) == SQLITE_OK, let u = upd {
            sqlite3_bind_int(u, 1, next ? 1 : 0)
            sqlite3_bind_text(u, 2, id, -1, SQLITE_TRANSIENT_IOS)
            sqlite3_step(u)
            sqlite3_finalize(u)
        }
        return next
    }

    func clearAllIndexes() {
        guard let db else { return }
        Self.exec(db, "DELETE FROM dir_cache; DELETE FROM photo_assets; VACUUM;")
    }

    // MARK: - Bounded LRU Disk Thumbnail Cache

    func thumbFileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return thumbsDir.appendingPathComponent("\(hex).jpg")
    }

    func saveThumbData(_ jpegData: Data, forKey key: String, maxBudgetBytes: Int64) {
        let url = thumbFileURL(forKey: key)
        try? jpegData.write(to: url, options: .atomic)
        enforceThumbBudget(maxBudgetBytes: maxBudgetBytes)
    }

    func loadThumbData(forKey key: String) -> Data? {
        let url = thumbFileURL(forKey: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return try? Data(contentsOf: url)
    }

    private func enforceThumbBudget(maxBudgetBytes: Int64) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: thumbsDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var total: Int64 = 0
        var entries: [(url: URL, size: Int64, date: Date)] = []
        for f in files {
            let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(v?.fileSize ?? 0)
            total += sz
            entries.append((f, sz, v?.contentModificationDate ?? .distantPast))
        }
        guard total > maxBudgetBytes else { return }
        let target = Int64(Double(maxBudgetBytes) * 0.80)
        for item in entries.sorted(by: { $0.date < $1.date }) {
            try? fm.removeItem(at: item.url)
            total -= item.size
            if total <= target { break }
        }
    }

    func clearThumbnailCache() {
        try? FileManager.default.removeItem(at: thumbsDir)
        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
    }

    func clearTempDownloads() {
        try? FileManager.default.removeItem(at: tempDownloadsDir)
    }

    func computeStorageBreakdown() -> MobileStorageBreakdown {
        MobileStorageBreakdown(
            sqliteIndexBytes: Self.dirSize(dbURL.deletingLastPathComponent()),
            thumbnailCacheBytes: Self.dirSize(thumbsDir),
            tempDownloadsBytes: Self.dirSize(tempDownloadsDir),
            openListCoreBytes: Self.dirSize(openListDir)
        )
    }

    private static func dirSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return 0 }
        var sum: Int64 = 0
        for case let f as URL in en {
            let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if v?.isRegularFile == true { sum += Int64(v?.fileSize ?? 0) }
        }
        return sum
    }

    private func bindOpt(_ stmt: OpaquePointer, _ idx: Int32, _ text: String?) {
        if let text { sqlite3_bind_text(stmt, idx, text, -1, SQLITE_TRANSIENT_IOS) }
        else { sqlite3_bind_null(stmt, idx) }
    }

    private func readStr(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL, let p = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: p)
    }
}
