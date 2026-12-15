import Foundation

/// Pairing information for a video file that has matching `.nfo` metadata and poster artwork
/// in the same directory (Kodi / Jellyfin / Emby / Plex conventions).
public struct MediaSidecarPairing: Sendable, Hashable {
    public let videoPath: String
    public let posterItem: RemoteFileItem
    public let nfoItem: RemoteFileItem

    public init(videoPath: String, posterItem: RemoteFileItem, nfoItem: RemoteFileItem) {
        self.videoPath = videoPath
        self.posterItem = posterItem
        self.nfoItem = nfoItem
    }
}

/// Result of analyzing a directory listing for paired video + `.nfo` + poster sidecar files.
public struct MediaSidecarAnalysis: Sendable {
    public let visibleItems: [RemoteFileItem]
    public let pairingsByVideoPath: [String: MediaSidecarPairing]
    public let hiddenSidecarPaths: Set<String>

    public var hiddenCount: Int { hiddenSidecarPaths.count }

    public func poster(forVideoPath path: String) -> RemoteFileItem? {
        pairingsByVideoPath[path]?.posterItem
    }

    public func nfo(forVideoPath path: String) -> RemoteFileItem? {
        pairingsByVideoPath[path]?.nfoItem
    }
}

/// Matches videos with same-stem `.nfo` and poster images so the UI can:
/// 1. Render the crisp poster thumbnail directly (skipping expensive video frame extraction)
/// 2. Automatically hide the paired `.nfo` and poster files for a clean media library view.
public enum MediaSidecarMatcher {
    public static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "ts", "webm", "m3u8",
        "mpg", "mpeg", "flv", "mts", "m2ts", "3gp", "wmv", "rmvb", "strm"
    ]

    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "avif", "heic", "bmp", "tif", "tiff"
    ]

    public static func isVideoFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return videoExtensions.contains(ext)
    }

    public static func isPosterImageFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    public static func isNFOFileName(_ name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == "nfo"
    }

    /// Analyzes a single directory's items.
    ///
    /// A video file `Movie.mkv` is paired when BOTH:
    /// - a matching `.nfo` exists (`Movie.nfo`, or `movie.nfo`/`tvshow.nfo` when the directory has a single video), AND
    /// - a matching poster image exists (`Movie-poster.*`, `Movie.*`, `Movie-cover.*`, `Movie-thumb.*`,
    ///   or `poster.*`/`folder.*`/`cover.*` when the directory has a single video).
    ///
    /// When `hideMatchedSidecars` is `true`, matched `.nfo` and poster files are excluded from `visibleItems`,
    /// while `pairingsByVideoPath` ALWAYS records the poster mapping so video thumbnails use the poster
    /// instead of expensive video frame extraction.
    public static func analyze(
        _ items: [RemoteFileItem],
        enabled: Bool = true,
        hideMatchedSidecars: Bool = true
    ) -> MediaSidecarAnalysis {
        guard enabled, !items.isEmpty else {
            return MediaSidecarAnalysis(
                visibleItems: items,
                pairingsByVideoPath: [:],
                hiddenSidecarPaths: []
            )
        }

        let files = items.filter { !$0.isDir }
        let videos = files.filter { isVideoFileName($0.name) }
        guard !videos.isEmpty else {
            return MediaSidecarAnalysis(
                visibleItems: items,
                pairingsByVideoPath: [:],
                hiddenSidecarPaths: []
            )
        }

        // Index NFO and image files by lowercase filename stem for O(1) lookup
        var nfoByStem: [String: RemoteFileItem] = [:]
        var imagesByStem: [String: [RemoteFileItem]] = [:]

        for file in files {
            let ns = file.name as NSString
            let ext = ns.pathExtension.lowercased()
            let stem = ns.deletingPathExtension.lowercased()
            if ext == "nfo" {
                nfoByStem[stem] = file
            } else if imageExtensions.contains(ext) {
                imagesByStem[stem, default: []].append(file)
            }
        }

        let singleVideoDir = videos.count == 1
        var pairings: [String: MediaSidecarPairing] = [:]
        var hiddenPaths: Set<String> = []

        for video in videos {
            let stem = (video.name as NSString).deletingPathExtension.lowercased()

            // 1. Find matching NFO
            let matchedNFO: RemoteFileItem? =
                nfoByStem[stem]
                ?? (singleVideoDir ? (nfoByStem["movie"] ?? nfoByStem["tvshow"]) : nil)

            // 2. Find matching Poster image (in priority order)
            var posterCandidateStems = [
                "\(stem)-poster",
                "\(stem)_poster",
                "\(stem).poster",
                stem,
                "\(stem)-cover",
                "\(stem)-thumb"
            ]
            if singleVideoDir {
                posterCandidateStems.append(contentsOf: ["poster", "folder", "cover"])
            }

            var matchedPoster: RemoteFileItem?
            for candidate in posterCandidateStems {
                if let list = imagesByStem[candidate], let best = preferredImage(from: list) {
                    matchedPoster = best
                    break
                }
            }

            // Activate pairing ONLY when BOTH matching NFO and Poster exist
            if let nfo = matchedNFO, let poster = matchedPoster {
                pairings[video.path] = MediaSidecarPairing(
                    videoPath: video.path,
                    posterItem: poster,
                    nfoItem: nfo
                )
                hiddenPaths.insert(nfo.path)
                hiddenPaths.insert(poster.path)
            }
        }

        let visible: [RemoteFileItem]
        if hideMatchedSidecars && !hiddenPaths.isEmpty {
            visible = items.filter { !hiddenPaths.contains($0.path) }
        } else {
            visible = items
        }

        return MediaSidecarAnalysis(
            visibleItems: visible,
            pairingsByVideoPath: pairings,
            hiddenSidecarPaths: hiddenPaths
        )
    }

    private static func preferredImage(from candidates: [RemoteFileItem]) -> RemoteFileItem? {
        let priority = ["jpg", "jpeg", "webp", "png", "avif", "heic"]
        return candidates.min { a, b in
            let ea = (a.name as NSString).pathExtension.lowercased()
            let eb = (b.name as NSString).pathExtension.lowercased()
            let ia = priority.firstIndex(of: ea) ?? Int.max
            let ib = priority.firstIndex(of: eb) ?? Int.max
            return ia < ib
        }
    }
}
