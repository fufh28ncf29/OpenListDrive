import AppKit
import AVFoundation
import AVKit
import ImageIO
import OpenListCore
import OpenListSDK
import SwiftUI
import UniformTypeIdentifiers

public enum MediaKind: String, Sendable {
    case folder
    case photo
    case video
    case audio
    case pdf
    case office
    case codeText
    case archive
    case other

    public static func classify(_ item: RemoteFileItem) -> MediaKind {
        if item.isDir { return .folder }
        let ext = (item.name as NSString).pathExtension.lowercased()
        if MediaSidecarMatcher.videoExtensions.contains(ext) {
            return .video
        }
        if MediaSidecarMatcher.imageExtensions.contains(ext) || ext == "gif" || ext == "svg" {
            return .photo
        }
        switch ext {
        case "aac", "flac", "mp3", "m4a", "wav", "aiff", "alac", "ogg", "opus":
            return .audio
        case "pdf":
            return .pdf
        case "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf":
            return .office
        case "txt", "md", "markdown", "json", "yaml", "yml", "xml", "swift", "py", "js", "tsx", "go", "rs", "c", "cpp", "h", "sh", "html", "css", "sql", "log", "toml", "ini", "nfo":
            return .codeText
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg":
            return .archive
        default:
            return .other
        }
    }

    public var displayName: String {
        switch self {
        case .folder: return "文件夹"
        case .photo: return "图片"
        case .video: return "视频"
        case .audio: return "音频"
        case .pdf: return "PDF 文档"
        case .office: return "办公文档"
        case .codeText: return "文本 / 代码"
        case .archive: return "压缩包"
        case .other: return "文件"
        }
    }

    public var symbolName: String {
        switch self {
        case .folder: return "folder.fill"
        case .photo: return "photo.fill"
        case .video: return "film.fill"
        case .audio: return "music.note"
        case .pdf: return "doc.richtext.fill"
        case .office: return "doc.text.fill"
        case .codeText: return "chevron.left.forwardslash.chevron.right"
        case .archive: return "doc.zipper"
        case .other: return "doc.fill"
        }
    }

    public var supportsInlineStreamPreview: Bool {
        self == .photo || self == .video || self == .audio
    }
}

/// Resolves crisp, full-resolution native macOS Finder icons (real 3D blue glass folders,
/// PDF, Pages, Office, ZIP, DMG, Swift, MP4, PNG, etc.) via `NSWorkspace.shared.icon(for:)`.
@MainActor
public enum NativeFinderIconProvider {
    private static var cache: [String: NSImage] = [:]

    public static func folderIcon() -> NSImage {
        if let hit = cache["__folder__"] { return hit }
        let img = NSWorkspace.shared.icon(for: .folder)
        img.size = NSSize(width: 128, height: 128)
        cache["__folder__"] = img
        return img
    }

    public static func icon(forName name: String, isDir: Bool) -> NSImage {
        if isDir { return folderIcon() }
        let ext = (name as NSString).pathExtension.lowercased()
        let key = ext.isEmpty ? "__data__" : "ext:\(ext)"
        if let hit = cache[key] { return hit }

        let type = (!ext.isEmpty ? UTType(filenameExtension: ext) : nil) ?? .data
        let img = NSWorkspace.shared.icon(for: type)
        img.size = NSSize(width: 128, height: 128)
        cache[key] = img
        return img
    }

    public static func icon(for item: RemoteFileItem) -> NSImage {
        icon(forName: item.name, isDir: item.isDir)
    }
}

/// Fast, navigation-cancellation-aware thumbnail & poster cover cache:
/// - Paired video + NFO + Poster: loads ONLY the lightweight poster image (ZERO video frame extraction!)
/// - Folder covers: checks local SQLite index first with ZERO extra directory RPCs (NEVER runs AVAssetImageGenerator for folders!)
/// - Cancels pending requests immediately on subfolder navigation so browsing never lags.
@MainActor
public final class MediaCoverCache {
    public static let shared = MediaCoverCache()

    private let cache = NSCache<NSString, NSImage>()
    private var activeImageJobs = 0
    private var activeVideoFrameJobs = 0
    public var generation = UUID()
    public var navigationEpoch: Int = 0

    private init() {
        cache.countLimit = 400
        cache.totalCostLimit = 96 * 1024 * 1024
    }

    public func reset() {
        cache.removeAllObjects()
        generation = UUID()
        navigationEpoch &+= 1
    }

    /// Cancels stale pending thumbnail jobs from the previous folder without flushing cached images.
    public func cancelPendingForNavigation() {
        navigationEpoch &+= 1
    }

    public func loadCover(
        for item: RemoteFileItem,
        overridePoster: RemoteFileItem? = nil,
        client: OpenListClient,
        database: MetadataDatabase? = nil,
        siteID: UUID? = nil,
        allowVideoFrameFallback: Bool = true
    ) async -> NSImage? {
        // 1. If a paired same-stem Poster exists (video + NFO + poster), ALWAYS load the poster directly
        //    and NEVER invoke AVAssetImageGenerator on the video!
        if let poster = overridePoster {
            return await loadLightweightImage(for: poster, client: client)
        }

        let kind = MediaKind.classify(item)

        // 2. For folders: ONLY use explicit item.thumb OR zero-network local SQLite index lookup!
        //    NEVER fire recursive listDirectory or video frame extraction per folder row (that caused subfolder lag!).
        if kind == .folder {
            if !item.thumb.isEmpty {
                return await loadLightweightImage(for: item, client: client)
            }
            if let database, let siteID,
               let indexedPoster = try? await database.findFolderPosterInIndex(siteID: siteID, folderPath: item.path) {
                return await loadLightweightImage(for: indexedPoster, client: client)
            }
            return nil
        }

        // 3. Photos or items with server-provided thumb
        if kind == .photo || !item.thumb.isEmpty {
            return await loadLightweightImage(for: item, client: client)
        }

        // 4. Video without paired poster: optional lightweight fallback (strictly capped to 2 concurrent jobs)
        if kind == .video && allowVideoFrameFallback {
            return await loadVideoFrame(for: item, client: client)
        }

        return nil
    }

    private func loadLightweightImage(for item: RemoteFileItem, client: OpenListClient) async -> NSImage? {
        let cacheKey = "img|\(item.path)|\(item.size)|\(item.modified?.timeIntervalSince1970 ?? 0)" as NSString
        if let hit = cache.object(forKey: cacheKey) {
            return hit
        }

        let startEpoch = navigationEpoch
        let currentGen = generation
        while activeImageJobs >= 4 && !Task.isCancelled && startEpoch == navigationEpoch {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        guard !Task.isCancelled, startEpoch == navigationEpoch, currentGen == generation else { return nil }

        activeImageJobs += 1
        defer { activeImageJobs -= 1 }

        var cgImage: CGImage?
        if !item.thumb.isEmpty, let thumbURL = URL(string: item.thumb, relativeTo: client.baseURL) {
            cgImage = try? await Self.loadImageThumbnail(from: thumbURL, maxPixels: 480, maxBytes: 4 * 1024 * 1024)
        }
        if cgImage == nil,
           !item.isDir,
           item.size <= 16 * 1024 * 1024,
           let streamURL = client.proxyStreamURL(for: item.path, sign: item.sign) {
            cgImage = try? await Self.loadImageThumbnail(from: streamURL, maxPixels: 480, maxBytes: 16 * 1024 * 1024)
        }

        guard let cg = cgImage, !Task.isCancelled, currentGen == generation else { return nil }
        let image = NSImage(cgImage: cg, size: .zero)
        cache.setObject(image, forKey: cacheKey, cost: cg.bytesPerRow * cg.height)
        return image
    }

    private func loadVideoFrame(for item: RemoteFileItem, client: OpenListClient) async -> NSImage? {
        let cacheKey = "vid|\(item.path)|\(item.size)|\(item.modified?.timeIntervalSince1970 ?? 0)" as NSString
        if let hit = cache.object(forKey: cacheKey) {
            return hit
        }

        let startEpoch = navigationEpoch
        let currentGen = generation
        while activeVideoFrameJobs >= 2 && !Task.isCancelled && startEpoch == navigationEpoch {
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        guard !Task.isCancelled, startEpoch == navigationEpoch, currentGen == generation else { return nil }

        activeVideoFrameJobs += 1
        defer { activeVideoFrameJobs -= 1 }

        guard let streamURL = client.proxyStreamURL(for: item.path, sign: item.sign),
              let cg = try? await Self.extractVideoFrame(from: streamURL),
              !Task.isCancelled, currentGen == generation else {
            return nil
        }
        let image = NSImage(cgImage: cg, size: .zero)
        cache.setObject(image, forKey: cacheKey, cost: cg.bytesPerRow * cg.height)
        return image
    }

    public nonisolated static func loadImageThumbnail(from url: URL, maxPixels: Int, maxBytes: Int) async throws -> CGImage {
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        let (data, response) = try await URLSession.shared.data(for: req)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, data.count <= maxBytes else {
            throw OpenListError.networkError("缩略图下载失败")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else {
            throw OpenListError.decodingError("无法解码图片缩略图")
        }
        return cg
    }

    public nonisolated static func extractVideoFrame(from url: URL) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 320)
        do {
            return try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image
        } catch {
            return try await generator.image(at: .zero).image
        }
    }
}

/// High-DPI Finder-native icon & media cover renderer.
/// - Renders full-res macOS Finder 3D folders & document icons when no media cover exists
/// - Uses paired poster artwork directly when a video has matching `.nfo` + poster (skipping video frame extraction!)
struct MediaThumbnailView: View {
    let item: RemoteFileItem
    let overridePoster: RemoteFileItem?
    let client: OpenListClient?
    let database: MetadataDatabase?
    let siteID: UUID?
    let allowVideoFrameFallback: Bool
    let large: Bool

    @ViewState private var thumbnail: NSImage?

    init(
        item: RemoteFileItem,
        overridePoster: RemoteFileItem? = nil,
        client: OpenListClient?,
        database: MetadataDatabase? = nil,
        siteID: UUID? = nil,
        allowVideoFrameFallback: Bool = true,
        large: Bool
    ) {
        self.item = item
        self.overridePoster = overridePoster
        self.client = client
        self.database = database
        self.siteID = siteID
        self.allowVideoFrameFallback = allowVideoFrameFallback
        self.large = large
    }

    var body: some View {
        let kind = MediaKind.classify(item)
        let boxWidth: CGFloat = large ? 136 : 36
        let boxHeight: CGFloat = large ? 96 : 30

        ZStack {
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: boxWidth, height: boxHeight)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: large ? 12 : 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: large ? 12 : 6, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.26), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(large ? 0.14 : 0.08), radius: large ? 8 : 3, x: 0, y: large ? 4 : 1)
                    .overlay(alignment: .bottomTrailing) {
                        if kind == .video || kind == .folder {
                            Image(systemName: kind == .folder ? "folder.fill" : "play.fill")
                                .font(.system(size: large ? 10 : 7, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(large ? 5 : 3)
                                .background(.ultraThinMaterial, in: Circle())
                                .environment(\.colorScheme, .dark)
                                .padding(large ? 6 : 2)
                        }
                    }
            } else {
                let nativeIcon = NativeFinderIconProvider.icon(for: item)
                let iconSize: CGFloat = large ? (item.isDir ? 82 : 74) : 28
                Image(nsImage: nativeIcon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .shadow(color: .black.opacity(large ? 0.12 : 0.04), radius: large ? 6 : 1, x: 0, y: large ? 3 : 1)
            }
        }
        .frame(width: boxWidth, height: boxHeight)
        .task(id: "\(item.path)|\(overridePoster?.path ?? "")|\(item.size)|\(MediaCoverCache.shared.generation.uuidString)") {
            thumbnail = nil
            guard let client else { return }
            try? await Task.sleep(nanoseconds: 35_000_000)
            guard !Task.isCancelled else { return }
            thumbnail = await MediaCoverCache.shared.loadCover(
                for: item,
                overridePoster: overridePoster,
                client: client,
                database: database,
                siteID: siteID,
                allowVideoFrameFallback: allowVideoFrameFallback
            )
        }
    }
}

/// Payload for opening the gallery-enabled media preview sheet with sibling navigation.
struct MediaGallerySession: Identifiable {
    let id = UUID()
    let items: [RemoteFileItem]
    let initialItem: RemoteFileItem
}

/// Built-in native online media gallery & player (Hi-DPI Image Gallery with Left/Right prev/next
/// navigation & adjacent prefetching + AVPlayer for Video/Audio + one-click Quick Look).
struct OnlineMediaPreviewSheet: View {
    @Bindable var coordinator: AppCoordinator
    let items: [RemoteFileItem]
    let initialItem: RemoteFileItem
    @Environment(\.dismiss) private var dismiss

    @ViewState private var currentIndex: Int = 0
    @ViewState private var image: NSImage?
    @ViewState private var player: AVPlayer?
    @ViewState private var errorMessage: String?
    @ViewState private var isLoading = true
    @ViewState private var prefetchedImages: [String: NSImage] = [:]

    private var currentItem: RemoteFileItem {
        guard items.indices.contains(currentIndex) else { return initialItem }
        return items[currentIndex]
    }

    private var hasPrevious: Bool { currentIndex > 0 }
    private var hasNext: Bool { currentIndex < items.count - 1 }

    init(coordinator: AppCoordinator, items: [RemoteFileItem], initialItem: RemoteFileItem) {
        self.coordinator = coordinator
        let effectiveItems = items.isEmpty ? [initialItem] : items
        self.items = effectiveItems
        self.initialItem = initialItem
        let startIdx = effectiveItems.firstIndex(where: { $0.path == initialItem.path }) ?? 0
        self._currentIndex = ViewState(initialValue: startIdx)
    }

    var body: some View {
        let activeItem = currentItem
        let kind = MediaKind.classify(activeItem)
        VStack(spacing: 0) {
            // Top Bar
            HStack(spacing: 12) {
                Image(nsImage: NativeFinderIconProvider.icon(for: activeItem))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(activeItem.name)
                        .font(.headline)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if items.count > 1 {
                            Text("\(currentIndex + 1) / \(items.count)")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                            Text("·").foregroundStyle(.tertiary)
                        }
                        Text("\(kind.displayName) · \(Formatters.byteCount(activeItem.size))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("使用 Quick Look 打开") {
                    dismiss()
                    Task { await coordinator.quickLookItem(activeItem) }
                }
                Button("下载到本地") {
                    Task { await coordinator.downloadItemToDefaultFolder(activeItem) }
                }
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)

            Divider()

            // Main Gallery / Player Canvas with Floating Liquid Glass Prev/Next Controls
            ZStack {
                Color.black.opacity(kind == .photo ? 0.92 : 0.96)

                if let errorMessage {
                    ContentUnavailableView(
                        "无法在线预览",
                        systemImage: "exclamationmark.triangle",
                        description: Text(errorMessage)
                    )
                    .environment(\.colorScheme, .dark)
                } else if let player {
                    VideoPlayer(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, items.count > 1 ? 64 : 16)
                        .padding(.vertical, 16)
                        .transition(.opacity)
                } else if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.large)
                        Text("正在加载 \(activeItem.name)…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .environment(\.colorScheme, .dark)
                }

                // Floating Left / Right Chevron Arrows
                if items.count > 1 {
                    HStack {
                        Button {
                            stepPrevious()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .liquidGlassCapsule(interactive: true)
                                .environment(\.colorScheme, .dark)
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasPrevious)
                        .opacity(hasPrevious ? 0.95 : 0.25)
                        .help("上一张 (←)")
                        .padding(.leading, 18)

                        Spacer()

                        Button {
                            stepNext()
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .liquidGlassCapsule(interactive: true)
                                .environment(\.colorScheme, .dark)
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasNext)
                        .opacity(hasNext ? 0.95 : 0.25)
                        .help("下一张 (→)")
                        .padding(.trailing, 18)
                    }
                }

                // Bottom Floating Liquid Glass Gallery Pill (Photos only so video scrub bar stays unobstructed)
                if items.count > 1 && kind == .photo {
                    VStack {
                        Spacer()
                        HStack(spacing: 14) {
                            Button {
                                stepPrevious()
                            } label: {
                                Label("上一张", systemImage: "chevron.left")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.plain)
                            .disabled(!hasPrevious)
                            .opacity(hasPrevious ? 1 : 0.35)

                            Text("\(currentIndex + 1) / \(items.count)")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .frame(minWidth: 52)

                            Button {
                                stepNext()
                            } label: {
                                HStack(spacing: 4) {
                                    Text("下一张")
                                    Image(systemName: "chevron.right")
                                }
                                .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.plain)
                            .disabled(!hasNext)
                            .opacity(hasNext ? 1 : 0.35)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule(interactive: true)
                        .environment(\.colorScheme, .dark)
                        .padding(.bottom, 16)
                    }
                }
            }
            .frame(minWidth: 880, minHeight: 540)
            .focusable()
            .onKeyPress(.leftArrow) {
                stepPrevious()
                return .handled
            }
            .onKeyPress(.rightArrow) {
                stepNext()
                return .handled
            }
        }
        .task(id: currentItem.path) {
            await loadMedia(for: currentItem)
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            prefetchedImages.removeAll()
        }
    }

    private func stepPrevious() {
        guard hasPrevious else { return }
        currentIndex -= 1
    }

    private func stepNext() {
        guard hasNext else { return }
        currentIndex += 1
    }

    private func loadMedia(for target: RemoteFileItem) async {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        errorMessage = nil

        let kind = MediaKind.classify(target)
        if kind == .photo, let cached = prefetchedImages[target.path] {
            image = cached
            isLoading = false
            prefetchNeighbors(around: currentIndex)
            return
        }

        image = nil
        isLoading = true
        defer { isLoading = false }

        guard let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else {
            errorMessage = "当前站点不支持在线流媒体预览，请点击上方「使用 Quick Look 打开」。"
            return
        }

        do {
            let streamURL = try await resolveStreamURL(for: target, client: client)
            try Task.checkCancellation()

            if kind == .photo {
                let cg = try await MediaCoverCache.loadImageThumbnail(from: streamURL, maxPixels: 4096, maxBytes: 64 * 1024 * 1024)
                try Task.checkCancellation()
                let img = NSImage(cgImage: cg, size: .zero)
                image = img
                prefetchedImages[target.path] = img
                trimPrefetchWindow(around: currentIndex)
                prefetchNeighbors(around: currentIndex)
            } else if kind == .video || kind == .audio {
                let avItem = AVPlayerItem(url: streamURL)
                avItem.preferredForwardBufferDuration = 8
                let p = AVPlayer(playerItem: avItem)
                player = p
                p.play()
            } else {
                errorMessage = "此格式支持通过系统 Quick Look 预览（支持 PDF、Word/Excel/PPT、代码与压缩包）。"
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "加载失败: \(error.localizedDescription)"
        }
    }

    private func resolveStreamURL(for target: RemoteFileItem, client: OpenListClient) async throws -> URL {
        // Fast path: if sign is already present, use proxyStreamURL directly without an extra /api/fs/get round trip!
        if !target.sign.isEmpty, let proxy = client.proxyStreamURL(for: target.path, sign: target.sign) {
            return proxy
        }
        let fullItem = try await client.getItem(path: target.path)
        if let proxy = client.proxyStreamURL(for: target.path, sign: fullItem.sign) {
            return proxy
        }
        if let raw = fullItem.rawURL, let u = URL(string: raw) {
            return u
        }
        throw OpenListError.driverUnsupported("无法获取媒体流地址")
    }

    private func prefetchNeighbors(around index: Int) {
        guard let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else { return }
        let neighborIndices = [index + 1, index - 1].filter { items.indices.contains($0) }
        for nIdx in neighborIndices {
            let neighbor = items[nIdx]
            guard MediaKind.classify(neighbor) == .photo,
                  prefetchedImages[neighbor.path] == nil else { continue }
            Task {
                if let url = try? await resolveStreamURL(for: neighbor, client: client),
                   let cg = try? await MediaCoverCache.loadImageThumbnail(from: url, maxPixels: 4096, maxBytes: 64 * 1024 * 1024) {
                    prefetchedImages[neighbor.path] = NSImage(cgImage: cg, size: .zero)
                    trimPrefetchWindow(around: currentIndex)
                }
            }
        }
    }

    private func trimPrefetchWindow(around index: Int) {
        guard prefetchedImages.count > 5 else { return }
        let keep = Set(
            max(0, index - 2)...min(items.count - 1, index + 2)
        ).map { items[$0].path }
        prefetchedImages = prefetchedImages.filter { keep.contains($0.key) }
    }
}
