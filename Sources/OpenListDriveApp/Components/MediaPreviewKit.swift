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
        switch ext {
        case "jpg", "jpeg", "png", "bmp", "webp", "avif", "gif", "heic", "heif", "tif", "tiff", "jxl", "svg":
            return .photo
        case "mp4", "mov", "m4v", "mkv", "avi", "ts", "webm", "m3u8", "mpg", "mpeg", "flv", "mts", "m2ts", "3gp":
            return .video
        case "aac", "flac", "mp3", "m4a", "wav", "aiff", "alac", "ogg", "opus":
            return .audio
        case "pdf":
            return .pdf
        case "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf":
            return .office
        case "txt", "md", "markdown", "json", "yaml", "yml", "xml", "swift", "py", "js", "tsx", "go", "rs", "c", "cpp", "h", "sh", "html", "css", "sql", "log", "toml", "ini":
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

/// Concurrent-limited in-memory thumbnail & folder cover cache supporting:
/// - Image thumbnails via ImageIO (`CGImageSourceCreateThumbnailAtIndex`)
/// - Video frame thumbnails via `AVAssetImageGenerator`
/// - Folder media covers (auto-detects poster/cover/video/photo inside folder)
@MainActor
public final class MediaCoverCache {
    public static let shared = MediaCoverCache()

    private let cache = NSCache<NSString, NSImage>()
    private var activeJobs = 0
    public var generation = UUID()

    private init() {
        cache.countLimit = 256
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    public func reset() {
        cache.removeAllObjects()
        generation = UUID()
    }

    public func loadCover(for item: RemoteFileItem, client: OpenListClient) async -> NSImage? {
        let kind = MediaKind.classify(item)
        guard kind == .photo || kind == .video || kind == .folder || !item.thumb.isEmpty else {
            return nil
        }

        let cacheKey = "\(item.path)|\(item.size)|\(item.modified?.timeIntervalSince1970 ?? 0)" as NSString
        if let hit = cache.object(forKey: cacheKey) {
            return hit
        }

        let currentGen = generation
        while activeJobs >= 4 && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        guard !Task.isCancelled, currentGen == generation else { return nil }

        activeJobs += 1
        defer { activeJobs -= 1 }

        guard let cg = try? await fetchCGImage(for: item, kind: kind, client: client),
              !Task.isCancelled, currentGen == generation else {
            return nil
        }
        let image = NSImage(cgImage: cg, size: .zero)
        cache.setObject(image, forKey: cacheKey, cost: cg.bytesPerRow * cg.height)
        return image
    }

    private func fetchCGImage(for item: RemoteFileItem, kind: MediaKind, client: OpenListClient) async throws -> CGImage {
        if !item.thumb.isEmpty, let thumbURL = URL(string: item.thumb, relativeTo: client.baseURL) {
            if let cg = try? await Self.loadImageThumbnail(from: thumbURL, maxPixels: 480, maxBytes: 4 * 1024 * 1024) {
                return cg
            }
        }

        switch kind {
        case .folder:
            let listing = try await client.listDirectory(path: item.path, page: 1, perPage: 24, refresh: false)
            let photos = listing.items.filter { MediaKind.classify($0) == .photo }
            let posters = photos.filter {
                ["poster", "cover", "folder", "fanart"].contains(($0.name as NSString).deletingPathExtension.lowercased())
            }
            let videos = listing.items.filter { MediaKind.classify($0) == .video }
            for candidate in Array(posters.prefix(1)) + Array(videos.prefix(1)) + Array(photos.prefix(1)) {
                try Task.checkCancellation()
                if let cg = try? await fetchCGImage(for: candidate, kind: MediaKind.classify(candidate), client: client) {
                    return cg
                }
            }
            throw OpenListError.notFound("目录无封面媒体")

        case .photo:
            guard item.size <= 16 * 1024 * 1024,
                  let streamURL = client.proxyStreamURL(for: item.path, sign: item.sign) else {
                throw OpenListError.driverUnsupported("图片过大或无代理流地址")
            }
            return try await Self.loadImageThumbnail(from: streamURL, maxPixels: 480, maxBytes: 16 * 1024 * 1024)

        case .video:
            guard let streamURL = client.proxyStreamURL(for: item.path, sign: item.sign) else {
                throw OpenListError.driverUnsupported("视频无代理流地址")
            }
            return try await Self.extractVideoFrame(from: streamURL)

        default:
            throw OpenListError.driverUnsupported("非媒体项")
        }
    }

    public nonisolated static func loadImageThumbnail(from url: URL, maxPixels: Int, maxBytes: Int) async throws -> CGImage {
        var req = URLRequest(url: url)
        req.timeoutInterval = 18
        let (data, response) = try await URLSession.shared.data(for: req)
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
/// Renders full-res macOS Finder 3D folders & document icons when no media cover exists,
/// and rounded glass-bordered media thumbnails with floating play/folder pills for media items.
struct MediaThumbnailView: View {
    let item: RemoteFileItem
    let client: OpenListClient?
    let large: Bool

    @ViewState private var thumbnail: NSImage?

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
                // Crisp native macOS Finder 3D folder / UTType document icon!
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
        .task(id: "\(item.path)|\(item.size)|\(MediaCoverCache.shared.generation.uuidString)") {
            thumbnail = nil
            guard let client else { return }
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            thumbnail = await MediaCoverCache.shared.loadCover(for: item, client: client)
        }
    }
}

/// Built-in native online media player (AVPlayer for Video/Audio + Hi-DPI Image Viewer)
/// paired with one-click native Quick Look (`QLPreviewPanel`) for PDF/Office/Code/Archives.
struct OnlineMediaPreviewSheet: View {
    @Bindable var coordinator: AppCoordinator
    let item: RemoteFileItem
    @Environment(\.dismiss) private var dismiss

    @ViewState private var image: NSImage?
    @ViewState private var player: AVPlayer?
    @ViewState private var errorMessage: String?
    @ViewState private var isLoading = true

    var body: some View {
        let kind = MediaKind.classify(item)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: NativeFinderIconProvider.icon(for: item))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text("\(kind.displayName) · \(Formatters.byteCount(item.size))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("使用 Quick Look 打开") {
                    dismiss()
                    Task { await coordinator.quickLookItem(item) }
                }
                Button("下载到本地") {
                    Task { await coordinator.downloadItemToDefaultFolder(item) }
                }
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)

            Divider()

            ZStack {
                if let errorMessage {
                    ContentUnavailableView(
                        "无法在线预览",
                        systemImage: "exclamationmark.triangle",
                        description: Text(errorMessage)
                    )
                } else if let player {
                    VideoPlayer(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.92))
                } else if isLoading {
                    ProgressView("正在加载在线媒体流…")
                }
            }
            .frame(minWidth: 820, minHeight: 500)
        }
        .task {
            await loadMedia()
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
    }

    private func loadMedia() async {
        isLoading = true
        defer { isLoading = false }
        guard let site = coordinator.selectedSite,
              let client = coordinator.client(for: site.id) else {
            errorMessage = "当前站点不支持在线流媒体预览，请点击上方「使用 Quick Look 打开」。"
            return
        }

        let kind = MediaKind.classify(item)
        do {
            let fullItem = try await client.getItem(path: item.path)
            let streamURL: URL
            if let proxy = client.proxyStreamURL(for: item.path, sign: fullItem.sign) {
                streamURL = proxy
            } else if let raw = fullItem.rawURL, let u = URL(string: raw) {
                streamURL = u
            } else {
                errorMessage = "无法获取媒体流地址"
                return
            }

            if kind == .photo {
                let cg = try await MediaCoverCache.loadImageThumbnail(from: streamURL, maxPixels: 4096, maxBytes: 64 * 1024 * 1024)
                image = NSImage(cgImage: cg, size: .zero)
            } else if kind == .video || kind == .audio {
                let avItem = AVPlayerItem(url: streamURL)
                avItem.preferredForwardBufferDuration = 8
                let p = AVPlayer(playerItem: avItem)
                player = p
                p.play()
            } else {
                errorMessage = "此格式支持通过系统 Quick Look 预览（支持 PDF、Word/Excel/PPT、代码与压缩包）。"
            }
        } catch {
            errorMessage = "加载失败: \(error.localizedDescription)"
        }
    }
}
