import AppKit
import AVFoundation
import Foundation
import Observation
import OpenListCore
import OpenListSDK

/// Synology Photos-grade incremental cloud photo/video scanner & on-demand thumbnail loader.
/// - Works seamlessly over OpenList `crypt` (rclone crypt) mounts because OpenList supports byte-level Range decryption!
/// - Reads ONLY 64KB Range headers per photo during scan (zero full-file downloads, zero bandwidth saturation!)
/// - Automatically pairs iPhone Live Photos (`.HEIC`/`.JPG` + `.MOV`) and persists full EXIF + GPS to SQLite.
@MainActor
@Observable
public final class PhotoLibraryService {
    public var sources: [PhotoSourceConfig] = []
    public var assets: [PhotoAsset] = []
    public var isScanning: Bool = false
    public var scanProgressText: String = ""
    public var scannedCount: Int = 0
    public var totalCandidateCount: Int = 0

    private let database: MetadataDatabase?
    private let thumbsDir: URL
    private let memThumbCache = NSCache<NSString, NSImage>()
    private var scanTask: Task<Void, Never>?
    private var inFlightThumbs: Set<String> = []

    public init(database: MetadataDatabase?, thumbsDir: URL) {
        self.database = database
        self.thumbsDir = thumbsDir
        self.memThumbCache.countLimit = 800
        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
    }

    public func reload(siteID: UUID?) async {
        guard let db = database, let siteID else {
            sources = []
            assets = []
            return
        }
        sources = (try? await db.fetchPhotoSources(siteID: siteID)) ?? []
        if let snapshot = try? await db.fetchPhotoAssets(siteID: siteID) { assets = snapshot }
        else { assets.removeAll { $0.siteID != siteID } }
    }

    public func addSource(siteID: UUID, remotePath: String, title: String?, client: OpenListClient?) async {
        guard let db = database else { return }
        let src = PhotoSourceConfig(siteID: siteID, remotePath: remotePath, title: title)
        try? await db.savePhotoSource(src)
        await reload(siteID: siteID)
        if let client, let saved = sources.first(where: { $0.remotePath == src.remotePath }) {
            startIncrementalScan(source: saved, client: client)
        }
    }

    public func removeSource(_ source: PhotoSourceConfig) async {
        guard let db = database else { return }
        try? await db.deletePhotoSource(id: source.id)
        await reload(siteID: source.siteID)
    }

    public func toggleFavorite(_ asset: PhotoAsset) async {
        guard let db = database else { return }
        if let next = try? await db.togglePhotoFavorite(id: asset.id),
           let idx = assets.firstIndex(where: { $0.id == asset.id }) {
            assets[idx].isFavorite = next
        }
    }

    public func stopScanning() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        scanProgressText = ""
    }

    public func startScanAll(siteID: UUID, client: OpenListClient) {
        let targets = sources.filter { $0.siteID == siteID }
        guard !targets.isEmpty else { return }
        stopScanning()
        isScanning = true
        scannedCount = 0
        totalCandidateCount = 0
        scanProgressText = "正在扫描相册目录…"

        scanTask = Task { [weak self] in
            guard let self else { return }
            for src in targets {
                if Task.isCancelled { break }
                await self.scanSingleSource(src, client: client)
            }
            await self.reload(siteID: siteID)
            self.isScanning = false
            self.scanProgressText = ""
        }
    }

    public func startIncrementalScan(source: PhotoSourceConfig, client: OpenListClient) {
        stopScanning()
        isScanning = true
        scannedCount = 0
        totalCandidateCount = 0
        scanProgressText = "正在扫描「\(source.title)」…"

        scanTask = Task { [weak self] in
            guard let self else { return }
            await self.scanSingleSource(source, client: client)
            await self.reload(siteID: source.siteID)
            self.isScanning = false
            self.scanProgressText = ""
        }
    }

    private func scanSingleSource(_ source: PhotoSourceConfig, client: OpenListClient) async {
        guard let db = database else { return }
        let existingSigs = (try? await db.fetchExistingPhotoSignatures(sourceID: source.id)) ?? [:]

        // Phase 1: Walk directory tree (reusing SQLite local index when fresh to keep API load minimal!)
        var queue: [String] = [source.remotePath]
        var visited: Set<String> = []
        var candidates: [(item: RemoteFileItem, mediaType: PhotoMediaType, pairedVideoPath: String?)] = []

        var cursor = 0
        while cursor < queue.count {
            if Task.isCancelled { return }
            let dir = queue[cursor]
            cursor += 1
            guard visited.insert(dir).inserted else { continue }

            let items: [RemoteFileItem]
            if let cached = try? await db.fetchCachedDirectoryListing(siteID: source.siteID, dirPath: dir),
               Date().timeIntervalSince(cached.indexedAt) < 1800 {
                items = cached.listing.items
            } else if let listing = try? await client.listAllEntries(path: dir, refresh: false) {
                try? await db.saveDirectoryListing(siteID: source.siteID, dirPath: dir, listing: listing)
                items = listing.items
            } else {
                continue
            }

            // Detect iPhone Live Photos (same stem .HEIC/.JPG + small .MOV in the same folder)
            var smallMovByStem: [String: RemoteFileItem] = [:]
            for item in items where !item.isDir {
                let ext = (item.name as NSString).pathExtension.lowercased()
                if ext == "mov" && item.size > 0 && item.size <= 18 * 1024 * 1024 {
                    let stem = (item.name as NSString).deletingPathExtension.lowercased()
                    smallMovByStem[stem] = item
                }
            }

            var consumedLiveMovPaths: Set<String> = []
            for item in items {
                if item.isDir {
                    if !item.name.hasPrefix(".") && !item.name.hasPrefix("@") {
                        queue.append(item.path)
                    }
                    continue
                }
                guard let kind = PhotoMetadataExtractor.classifyExtension(item.name) else { continue }
                if kind == .photo {
                    let stem = (item.name as NSString).deletingPathExtension.lowercased()
                    if let pairedMov = smallMovByStem[stem] {
                        consumedLiveMovPaths.insert(pairedMov.path)
                        candidates.append((item, .livePhoto, pairedMov.path))
                    } else {
                        candidates.append((item, .photo, nil))
                    }
                }
            }
            for item in items where !item.isDir {
                guard PhotoMetadataExtractor.classifyExtension(item.name) == .video else { continue }
                if consumedLiveMovPaths.contains(item.path) { continue }
                candidates.append((item, .video, nil))
            }

            totalCandidateCount = candidates.count
            scanProgressText = "正在发现媒体：\(source.title)（已发现 \(candidates.count) 项）"
        }

        // Phase 2: Filter to ONLY new or modified items (true incremental scan!)
        let toProcess = candidates.filter { cand in
            guard let prev = existingSigs[cand.item.path] else { return true }
            if prev.size != cand.item.size { return true }
            if let m1 = prev.modified, let m2 = cand.item.modified?.timeIntervalSince1970, abs(m1 - m2) > 2 {
                return true
            }
            return false
        }

        totalCandidateCount = toProcess.count
        scannedCount = 0
        if toProcess.isEmpty {
            _ = try? await db.updatePhotoSourceScanStats(sourceID: source.id, scannedAt: Date())
            return
        }

        // Phase 3: Throttled 64KB HTTP Range EXIF extraction (max 4 concurrent requests, NEVER saturates bandwidth!)
        let thumbsDirURL = self.thumbsDir
        var pendingBatch: [PhotoAsset] = []
        var lastSnapshot = Date.distantPast
        let chunkSize = 4
        var idx = 0

        while idx < toProcess.count {
            if Task.isCancelled { break }
            let end = min(idx + chunkSize, toProcess.count)
            let slice = Array(toProcess[idx..<end])
            idx = end

            let batchResults: [PhotoAsset] = await withTaskGroup(of: PhotoAsset?.self) { group in
                for cand in slice {
                    group.addTask {
                        let item = cand.item
                        let key = PhotoMetadataExtractor.thumbCacheKey(siteID: source.siteID, remotePath: item.path, size: item.size)
                        let thumbFile = thumbsDirURL.appendingPathComponent("\(key).jpg")
                        var headerData = Data()

                        if cand.mediaType == .photo || cand.mediaType == .livePhoto {
                            // Read ONLY first 64KB via HTTP Range -> zero full-file download!
                            if let d = try? await client.downloadRange(item: item, offset: 0, length: 65536) {
                                headerData = d
                            }
                        }

                        let meta = PhotoMetadataExtractor.extract(
                            fromHeaderData: headerData,
                            fileName: item.name,
                            remoteModified: item.modified,
                            thumbnailSaveURL: thumbFile
                        )
                        return PhotoAsset(
                            siteID: source.siteID,
                            sourceID: source.id,
                            remotePath: item.path,
                            parentDir: item.parentPath.isEmpty ? OpenListPath.parent(of: item.path) : item.parentPath,
                            name: item.name,
                            size: item.size,
                            mediaType: cand.mediaType,
                            takenAt: meta.takenAt,
                            remoteModified: item.modified,
                            width: meta.width,
                            height: meta.height,
                            durationSeconds: 0,
                            cameraMake: meta.cameraMake,
                            cameraModel: meta.cameraModel,
                            lensModel: meta.lensModel,
                            focalLength: meta.focalLength,
                            aperture: meta.aperture,
                            iso: meta.iso,
                            shutterSpeed: meta.shutterSpeed,
                            gpsLatitude: meta.gpsLatitude,
                            gpsLongitude: meta.gpsLongitude,
                            pairedVideoPath: cand.pairedVideoPath,
                            thumbCacheKey: key,
                            remoteThumbURL: item.thumb.isEmpty ? nil : item.thumb,
                            isFavorite: false,
                            provider: item.provider
                        )
                    }
                }
                var out: [PhotoAsset] = []
                for await res in group {
                    if let asset = res { out.append(asset) }
                }
                return out
            }

            pendingBatch.append(contentsOf: batchResults)
            scannedCount += slice.count
            scanProgressText = "正在解析 EXIF：\(scannedCount) / \(totalCandidateCount)（64KB 省流模式）"

            if pendingBatch.count >= 20 || idx >= toProcess.count {
                try? await db.upsertPhotoAssets(pendingBatch)
                pendingBatch.removeAll(keepingCapacity: true)
                // Keep database batches small without refetching the entire library every 20 items.
                if Date().timeIntervalSince(lastSnapshot) >= 5 || idx == toProcess.count {
                    await reload(siteID: source.siteID)
                    lastSnapshot = Date()
                }
            }
        }

        _ = try? await db.updatePhotoSourceScanStats(sourceID: source.id, scannedAt: Date())
    }

    // MARK: - On-Demand Disk-Cached Thumbnail Loader (360px JPEG, Never Reloads From Cloud Twice!)

    public func cachedThumbnail(for asset: PhotoAsset) -> NSImage? {
        let key = asset.thumbCacheKey as NSString
        if let mem = memThumbCache.object(forKey: key) {
            return mem
        }
        let diskURL = thumbsDir.appendingPathComponent("\(asset.thumbCacheKey).jpg")
        if FileManager.default.fileExists(atPath: diskURL.path),
           let img = NSImage(contentsOf: diskURL) {
            memThumbCache.setObject(img, forKey: key)
            return img
        }
        return nil
    }

    public func loadThumbnail(for asset: PhotoAsset, client: OpenListClient?) async -> NSImage? {
        if let hit = cachedThumbnail(for: asset) { return hit }
        guard let client, !inFlightThumbs.contains(asset.thumbCacheKey) else { return nil }
        inFlightThumbs.insert(asset.thumbCacheKey)
        defer { inFlightThumbs.remove(asset.thumbCacheKey) }

        let diskURL = thumbsDir.appendingPathComponent("\(asset.thumbCacheKey).jpg")
        let key = asset.thumbCacheKey as NSString

        // 1. Prefer OpenList's pre-generated thumb URL if available (instant tiny transfer!)
        if let thumbStr = asset.remoteThumbURL, !thumbStr.isEmpty, let url = URL(string: thumbStr) {
            if let (data, resp) = try? await URLSession.shared.data(from: url),
               let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               PhotoMetadataExtractor.saveDownscaledJPEG(fromImageData: data, maxPixelSize: 360, to: diskURL),
               let img = NSImage(contentsOf: diskURL) {
                memThumbCache.setObject(img, forKey: key)
                return img
            }
        }

        // 2. For photos without embedded EXIF thumb: download image only when visible in viewport & cache 360px JPEG locally!
        if asset.mediaType == .photo || asset.mediaType == .livePhoto {
            // Guard against huge 100MB+ RAW files auto-downloading in grid
            if asset.size > 0 && asset.size <= 35 * 1024 * 1024,
               let fullItem = try? await client.getItem(path: asset.remotePath),
               let data = try? await client.downloadRange(item: fullItem, offset: 0, length: asset.size),
               PhotoMetadataExtractor.saveDownscaledJPEG(fromImageData: data, maxPixelSize: 360, to: diskURL),
               let img = NSImage(contentsOf: diskURL) {
                memThumbCache.setObject(img, forKey: key)
                return img
            }
        } else if asset.mediaType == .video {
            // 3. For videos: extract a single lightweight frame via AVAssetImageGenerator on OpenList stream URL
            if let fullItem = try? await client.getItem(path: asset.remotePath),
               let streamURL = try? await client.buildProxyStreamURL(remotePath: fullItem.path, sign: fullItem.sign) {
                let avAsset = AVURLAsset(url: streamURL)
                let gen = AVAssetImageGenerator(asset: avAsset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 420, height: 420)
                if let cg = try? await gen.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image,
                   PhotoMetadataExtractor.saveCGImageAsJPEG(cg, to: diskURL),
                   let img = NSImage(contentsOf: diskURL) {
                    memThumbCache.setObject(img, forKey: key)
                    return img
                }
            }
        }
        return nil
    }
}
