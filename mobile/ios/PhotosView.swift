import SwiftUI
import UIKit

enum PhotoTimelineGranularity: String, CaseIterable, Identifiable {
    case day = "按日"
    case month = "按月"
    case year = "按年"
    var id: String { rawValue }
}

enum PhotoBrowseMode: String, CaseIterable, Identifiable {
    case timeline = "时间轴"
    case folders = "文件夹"
    var id: String { rawValue }
}

enum PhotoFilterKind: String, CaseIterable, Identifiable {
    case all = "全部"
    case photos = "照片"
    case videos = "视频"
    case live = "实况"
    case favorites = "收藏"
    var id: String { rawValue }
}

/// Synology Photos / Apple Photos inspired Cloud Timeline for iOS:
/// - True pinch-to-zoom column density (1 / 2 / 3 / 4 / 5 columns) with haptics
/// - Day / Month / Year granularity + Timeline / Folder mode toggle
/// - Floating right-side Year/Month quick scrubber
/// - SQLite instant warm load + incremental background scanner + 96 KiB Range EXIF enrichment
/// - Real video thumbnails via AVAssetImageGenerator
struct PhotosView: View {
    let drive: Drive
    @Binding var albumRoot: String
    @AppStorage("thumbBudgetMB") private var thumbBudgetMB = 256
    @AppStorage("allowFullThumb") private var allowFullThumb = true
    @AppStorage("photoRiverLayout") private var useRiverLayout = true

    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var assets: [PhotoAssetRecord] = []
    @State private var columnCount: Int = 2
    @State private var didInitColumns = false
    @State private var browseMode: PhotoBrowseMode = .timeline
    @State private var granularity: PhotoTimelineGranularity = .day
    @State private var filterKind: PhotoFilterKind = .all
    @State private var searchText = ""

    @State private var isScanning = false
    @State private var scanProgressText = ""
    @State private var scanError: String?
    @State private var scanTask: Task<Void, Never>?

    @State private var viewerSelection: ViewerLaunch?
    @State private var activeFolderPath: String?

    struct ViewerLaunch: Identifiable {
        let id = UUID()
        let items: [PhotoAssetRecord]
        let index: Int
    }

    private var filteredAssets: [PhotoAssetRecord] {
        assets.filter { a in
            if let folder = activeFolderPath, browseMode == .folders, a.parentDir != folder {
                return false
            }
            switch filterKind {
            case .all: break
            case .photos: if a.isVideo { return false }
            case .videos: if !a.isVideo { return false }
            case .live: if !a.isLivePhoto { return false }
            case .favorites: if !a.isFavorite { return false }
            }
            if !searchText.isEmpty {
                let q = searchText.lowercased()
                let hitName = a.name.lowercased().contains(q)
                let hitCam = (a.exif.cameraSummary ?? "").lowercased().contains(q)
                let hitFolder = a.parentDir.lowercased().contains(q)
                if !hitName && !hitCam && !hitFolder { return false }
            }
            return true
        }
    }

    private var timelineSections: [(key: String, title: String, items: [PhotoAssetRecord])] {
        let cal = Calendar.current
        let groups = Dictionary(grouping: filteredAssets) { record -> String in
            let d = record.exif.takenAt ?? record.takenAt
            guard d.timeIntervalSince1970 > 0 else { return "0000-00-00" }
            let c = cal.dateComponents([.year, .month, .day], from: d)
            let y = c.year ?? 0, m = c.month ?? 0, da = c.day ?? 0
            switch granularity {
            case .year: return String(format: "%04d", y)
            case .month: return String(format: "%04d-%02d", y, m)
            case .day: return String(format: "%04d-%02d-%02d", y, m, da)
            }
        }
        return groups.keys.sorted(by: >).map { k in
            let list = (groups[k] ?? []).sorted { ($0.exif.takenAt ?? $0.takenAt) > ($1.exif.takenAt ?? $1.takenAt) }
            let title: String
            if k == "0000-00-00" { title = "未知日期" }
            else {
                let parts = k.split(separator: "-")
                if parts.count == 3 { title = "\(parts[0])年\(Int(parts[1]) ?? 0)月\(Int(parts[2]) ?? 0)日" }
                else if parts.count == 2 { title = "\(parts[0])年\(Int(parts[1]) ?? 0)月" }
                else { title = "\(k)年" }
            }
            return (k, title, list)
        }
    }

    private var folderGroups: [(folder: String, count: Int, cover: PhotoAssetRecord)] {
        let grouped = Dictionary(grouping: assets, by: \.parentDir)
        return grouped.keys.sorted().compactMap { key in
            guard let list = grouped[key], let first = list.first else { return nil }
            return (key, list.count, first)
        }
    }

    private var gridColumns: [GridItem] {
        let spacing: CGFloat = columnCount <= 2 ? 6 : 2.5
        return Array(repeating: GridItem(.flexible(), spacing: spacing), count: max(1, min(5, columnCount)))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientGlassBackdrop()

                if albumRoot.isEmpty {
                    emptyUnconfiguredView
                } else {
                    ScrollViewReader { proxy in
                        ZStack(alignment: .trailing) {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: []) {
                                    // Top Liquid Glass Filter & Mode Control Strip
                                    controlHeader

                                    if browseMode == .folders && activeFolderPath == nil {
                                        folderGridView
                                    } else if filteredAssets.isEmpty {
                                        emptyResultView
                                    } else {
                                        if let folder = activeFolderPath, browseMode == .folders {
                                            HStack {
                                                Button {
                                                    withAnimation { activeFolderPath = nil }
                                                } label: {
                                                    Label("返回相册目录", systemImage: "chevron.left")
                                                        .font(.subheadline.weight(.medium))
                                                }
                                                Spacer()
                                                Text((folder as NSString).lastPathComponent)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.horizontal, 16)
                                        }

                                        let sections = timelineSections
                                        let flat = sections.flatMap(\.items)
                                        ForEach(sections, id: \.key) { section in
                                            VStack(alignment: .leading, spacing: 6) {
                                                HStack {
                                                    Text(section.title)
                                                        .font(.headline.weight(.semibold))
                                                    Spacer()
                                                    Text("\(section.items.count) 项")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.top, 4)
                                                .id(section.key)

                                                let spacing: CGFloat = useRiverLayout ? 3 : (columnCount <= 2 ? 6 : 2.5)
                                                if useRiverLayout && columnCount >= 2 {
                                                    RiverMasonrySection(
                                                        items: section.items,
                                                        columns: max(2, min(4, columnCount)),
                                                        spacing: spacing,
                                                        drive: drive,
                                                        allowFull: allowFullThumb,
                                                        budgetMB: thumbBudgetMB
                                                    ) { record in
                                                        if let idx = flat.firstIndex(where: { $0.id == record.id }) {
                                                            viewerSelection = ViewerLaunch(items: flat, index: idx)
                                                        }
                                                    }
                                                    .padding(.horizontal, 2)
                                                } else {
                                                    LazyVGrid(columns: gridColumns, spacing: spacing) {
                                                        ForEach(section.items) { record in
                                                            PhotoTileCell(
                                                                record: record,
                                                                drive: drive,
                                                                columnCount: columnCount,
                                                                allowFull: allowFullThumb,
                                                                budgetMB: thumbBudgetMB
                                                            )
                                                            .onTapGesture {
                                                                if let idx = flat.firstIndex(where: { $0.id == record.id }) {
                                                                    viewerSelection = ViewerLaunch(items: flat, index: idx)
                                                                }
                                                            }
                                                        }
                                                    }
                                                    .padding(.horizontal, columnCount <= 2 ? 12 : 2)
                                                }
                                            }
                                        }
                                    }
                                }
                                .padding(.bottom, 96)
                            }
                            // Smooth, lag-free pinch gesture: commit column density change ONCE onEnded (no per-frame layout thrashing!)
                            .simultaneousGesture(
                                MagnifyGesture()
                                    .onEnded { value in
                                        if value.magnification > 1.28 && columnCount > 1 {
                                            withAnimation(.easeOut(duration: 0.2)) {
                                                columnCount -= 1
                                            }
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        } else if value.magnification < 0.76 && columnCount < 4 {
                                            withAnimation(.easeOut(duration: 0.2)) {
                                                columnCount += 1
                                            }
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        }
                                    }
                            )
                            .refreshable {
                                startScan(forceRefresh: true)
                            }

                            // Floating Right-Side Quick Year/Month Scrubber (when > 4 sections)
                            if browseMode == .timeline || activeFolderPath != nil {
                                let sections = timelineSections
                                if sections.count >= 5 {
                                    quickDateScrubber(sections: sections, proxy: proxy)
                                }
                            }
                        }
                    }
                }

                // Floating Liquid Glass Scan Status Pill
                if isScanning {
                    VStack {
                        Spacer()
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(scanProgressText.isEmpty ? "正在扫描云端相册..." : scanProgressText)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Button("暂停") {
                                scanTask?.cancel()
                                isScanning = false
                            }
                            .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .liquidGlassCapsule()
                        .padding(.bottom, 16)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("时光相册")
            .searchable(text: $searchText, prompt: "搜索照片、相机或目录")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    // Column density & River/Grid selector menu
                    Menu {
                        Section("排列样式") {
                            Toggle(isOn: $useRiverLayout) {
                                Label("River 瀑布流（自然比例）", systemImage: "rectangle.3.group")
                            }
                        }
                        Section("视图列数（支持双指捏合切换）") {
                            ForEach([1, 2, 3, 4], id: \.self) { cols in
                                Button {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        columnCount = cols
                                    }
                                } label: {
                                    Label(cols == 1 ? "1 列（沉浸大图）" : "\(cols) 列", systemImage: columnCount == cols ? "checkmark" : "square.grid.2x2")
                                }
                            }
                        }
                        Section("时间分组粒度") {
                            ForEach(PhotoTimelineGranularity.allCases) { g in
                                Button {
                                    withAnimation { granularity = g }
                                } label: {
                                    Label(g.rawValue, systemImage: granularity == g ? "checkmark" : "calendar")
                                }
                            }
                        }
                        Section("扫描与缓存") {
                            Button { startScan(forceRefresh: true) } label: {
                                Label("立即增量扫描云端相册", systemImage: "arrow.clockwise")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .onAppear {
                if !didInitColumns {
                    columnCount = UIDevice.current.userInterfaceIdiom == .pad ? 4 : 2
                    didInitColumns = true
                }
                loadWarmCacheThenScan()
            }
            .onChange(of: albumRoot) { _, _ in
                activeFolderPath = nil
                loadWarmCacheThenScan()
            }
            .onChange(of: drive.siteID) { _, _ in
                activeFolderPath = nil
                loadWarmCacheThenScan()
            }
            .onDisappear {
                scanTask?.cancel()
            }
            .fullScreenCover(item: $viewerSelection) { launch in
                PhotoPagerSheet(
                    items: launch.items,
                    initialIndex: launch.index,
                    drive: drive,
                    onToggleFavorite: { id, fav in
                        if let i = assets.firstIndex(where: { $0.id == id }) {
                            assets[i].isFavorite = fav
                        }
                    },
                    onUpdateExif: { id, exif in
                        if let i = assets.firstIndex(where: { $0.id == id }) {
                            assets[i].exif = exif
                            if let t = exif.takenAt { assets[i].takenAt = t }
                        }
                    }
                )
            }
        }
    }

    private var controlHeader: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Picker("模式", selection: $browseMode) {
                    ForEach(PhotoBrowseMode.allCases) { m in Text(m.rawValue).tag(m) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 190)

                Spacer()

                if browseMode == .timeline {
                    Picker("粒度", selection: $granularity) {
                        ForEach(PhotoTimelineGranularity.allCases) { g in Text(g.rawValue).tag(g) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 185)
                }
            }
            .padding(.horizontal, 14)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(PhotoFilterKind.allCases) { kind in
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) { filterKind = kind }
                        } label: {
                            Text(kind.rawValue)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .foregroundStyle(filterKind == kind ? Color.white : Color.primary)
                                .background(
                                    filterKind == kind ? Color.accentColor : Color(uiColor: .secondarySystemFill),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Text("· \(filteredAssets.count) 项 · \(columnCount)列(双指缩放)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }
                .padding(.horizontal, 14)
            }

            if let err = scanError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(err).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("重试") { startScan(forceRefresh: false) }.font(.caption.weight(.semibold))
                }
                .padding(12)
                .liquidGlassCard(cornerRadius: 14)
                .padding(.horizontal, 14)
            }
        }
        .padding(.top, 4)
    }

    private var folderGridView: some View {
        let cols = [GridItem(.adaptive(minimum: sizeClass == .regular ? 170 : 148), spacing: 12)]
        return LazyVGrid(columns: cols, spacing: 14) {
            ForEach(folderGroups, id: \.folder) { group in
                Button {
                    withAnimation { activeFolderPath = group.folder }
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        ZStack(alignment: .bottomTrailing) {
                            RemoteThumbImage(item: group.cover.entry, drive: drive, allowFull: allowFullThumb, budgetMB: thumbBudgetMB)
                                .frame(height: 132)
                                .frame(maxWidth: .infinity)
                                .clipped()
                            Text("\(group.count)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.55), in: Capsule())
                                .padding(8)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                        Text((group.folder as NSString).lastPathComponent.isEmpty ? "根目录" : (group.folder as NSString).lastPathComponent)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(group.folder)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(10)
                    .liquidGlassCard(cornerRadius: 18)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
    }

    private func quickDateScrubber(sections: [(key: String, title: String, items: [PhotoAssetRecord])], proxy: ScrollViewProxy) -> some View {
        // Sample up to 10 evenly spaced year-month markers for quick tap jump
        let strideStep = max(1, sections.count / 10)
        let anchors = Swift.stride(from: 0, to: sections.count, by: strideStep).map { sections[$0] }
        return VStack(spacing: 4) {
            ForEach(anchors, id: \.key) { anchor in
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(anchor.key, anchor: .top)
                    }
                    UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                } label: {
                    Text(String(anchor.key.prefix(7)))
                        .font(.system(size: 9, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 3)
        .liquidGlassCapsule(interactive: false)
        .padding(.trailing, 6)
    }

    private var emptyUnconfiguredView: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.stack")
                .font(.system(size: 52))
                .foregroundStyle(.tint)
            Text("尚未选择时光相册目录")
                .font(.title3.weight(.semibold))
            Text("前往「文件」标签页，进入你的照片目录（含 Crypt 解密目录），长按文件夹或点击右上角菜单选择「设为时光相册」即可。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .padding(28)
        .liquidGlassCard(cornerRadius: 24)
        .padding(24)
    }

    private var emptyResultView: some View {
        VStack(spacing: 10) {
            Image(systemName: isScanning ? "sparkles" : "photo.on.rectangle.angled")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(isScanning ? "正在发现云端照片与视频..." : "当前筛选条件下暂无内容")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
    }

    private func loadWarmCacheThenScan() {
        scanTask?.cancel()
        guard !albumRoot.isEmpty else { assets = []; return }
        Task {
            let cached = await MobileDatabase.shared.loadPhotos(siteID: drive.siteID, sourcePath: albumRoot)
            await MainActor.run {
                assets = cached
            }
            if cached.isEmpty {
                startScan(forceRefresh: false)
            }
        }
    }

    private func startScan(forceRefresh: Bool) {
        scanTask?.cancel()
        guard !albumRoot.isEmpty else { return }
        isScanning = true
        scanError = nil
        scanProgressText = "正在连接 \(drive.siteName)..."

        scanTask = Task {
            var cursor = Cursor(root: albumRoot)
            let existingFavs = Set(assets.filter(\.isFavorite).map(\.id))
            let existingExif = Dictionary(assets.map { ($0.id, $0.exif) }, uniquingKeysWith: { first, _ in first })

            do {
                var batches = 0
                while !cursor.queue.isEmpty {
                    try Task.checkCancellation()
                    let dir = cursor.queue[0]
                    let page = try await drive.list(dir, page: cursor.page, refresh: forceRefresh && batches == 0)
                    cursor.accept(page)
                    batches += 1

                    let pairedMovIDs = Set(cursor.photos.values.compactMap { $0.photo ? cursor.movies[$0.stem]?.id : nil })
                    let records: [PhotoAssetRecord] = cursor.photos.values.compactMap { entry in
                        if pairedMovIDs.contains(entry.id) { return nil }
                        let recordID = "\(drive.siteID)::\(entry.id)"
                        let paired = entry.photo ? cursor.movies[entry.stem] : nil
                        let cachedExif = existingExif[recordID] ?? ExifInfo()
                        return PhotoAssetRecord(
                            id: recordID,
                            siteID: drive.siteID,
                            sourcePath: albumRoot,
                            remotePath: entry.id,
                            parentDir: entry.folder,
                            name: entry.name,
                            size: entry.size,
                            isVideo: entry.video,
                            isLivePhoto: paired != nil,
                            takenAt: cachedExif.takenAt ?? entry.bestCaptureDate,
                            modified: entry.modified,
                            sign: entry.sign,
                            thumb: entry.thumb,
                            pairedVideoPath: paired?.id,
                            pairedVideoSign: paired?.sign,
                            isFavorite: existingFavs.contains(recordID),
                            exif: cachedExif
                        )
                    }.sorted { ($0.exif.takenAt ?? $0.takenAt) > ($1.exif.takenAt ?? $1.takenAt) }

                    await MobileDatabase.shared.upsertPhotos(records)
                    await MainActor.run {
                        assets = records
                        scanProgressText = "已索引 \(records.count) 项（剩余 \(cursor.queue.count) 目录）"
                    }
                }

                await MainActor.run {
                    isScanning = false
                    scanProgressText = ""
                }
                MobileDiagnostics.shared.info("Photos", "Scan completed for \(albumRoot): \(assets.count) items")

                // Gentle background 96 KiB EXIF enrichment for newest 60 photos lacking EXIF
                let needExif = await MainActor.run {
                    assets.filter { !$0.isVideo && $0.exif.width == 0 && $0.exif.cameraModel == nil }.prefix(60)
                }
                for rec in needExif {
                    if Task.isCancelled { break }
                    if let exif = await Images.shared.fetchExif(rec.entry, drive: drive) {
                        await MobileDatabase.shared.updatePhotoExif(id: rec.id, exif: exif)
                        await MainActor.run {
                            if let idx = assets.firstIndex(where: { $0.id == rec.id }) {
                                assets[idx].exif = exif
                                if let t = exif.takenAt { assets[idx].takenAt = t }
                            }
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    MobileDiagnostics.shared.error("Photos", "Scan error on \(albumRoot): \(error.localizedDescription)")
                    await MainActor.run {
                        isScanning = false
                        scanError = "扫描中断：\(error.localizedDescription)"
                    }
                }
            }
        }
    }
}

/// Lightweight balanced River / Masonry Waterfall section (no heavy GeometryReader thrashing).
private struct RiverMasonrySection: View {
    let items: [PhotoAssetRecord]
    let columns: Int
    let spacing: CGFloat
    let drive: Drive
    let allowFull: Bool
    let budgetMB: Int
    let onTap: (PhotoAssetRecord) -> Void

    private var distributed: [[(record: PhotoAssetRecord, ratio: CGFloat)]] {
        var cols: [[(record: PhotoAssetRecord, ratio: CGFloat)]] = Array(repeating: [], count: max(1, columns))
        var heights: [CGFloat] = Array(repeating: 0, count: max(1, columns))
        let pattern: [CGFloat] = [0.76, 1.18, 0.92, 1.32, 0.82, 1.05]
        for (i, item) in items.enumerated() {
            let ratio: CGFloat
            if item.exif.width > 0 && item.exif.height > 0 {
                let r = CGFloat(item.exif.height) / CGFloat(item.exif.width)
                ratio = min(1.55, max(0.62, r))
            } else {
                ratio = pattern[(abs(item.id.hashValue) + i) % pattern.count]
            }
            let minIdx = heights.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
            cols[minIdx].append((item, ratio))
            heights[minIdx] += ratio
        }
        return cols
    }

    var body: some View {
        let cols = distributed
        HStack(alignment: .top, spacing: spacing) {
            ForEach(0..<cols.count, id: \.self) { cIdx in
                LazyVStack(spacing: spacing) {
                    ForEach(cols[cIdx], id: \.record.id) { pair in
                        RiverPhotoTile(
                            record: pair.record,
                            aspectRatio: 1.0 / pair.ratio,
                            drive: drive,
                            allowFull: allowFull,
                            budgetMB: budgetMB
                        )
                        .onTapGesture { onTap(pair.record) }
                    }
                }
            }
        }
    }
}

private struct RiverPhotoTile: View {
    let record: PhotoAssetRecord
    let aspectRatio: CGFloat
    let drive: Drive
    let allowFull: Bool
    let budgetMB: Int

    var body: some View {
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                ZStack(alignment: .bottomLeading) {
                    RemoteThumbImage(item: record.entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB, contentMode: .fill)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()

                    if record.isVideo || record.isLivePhoto || record.isFavorite {
                        HStack(spacing: 4) {
                            if record.isFavorite {
                                Image(systemName: "heart.fill").font(.system(size: 11)).foregroundStyle(.white)
                            }
                            if record.isLivePhoto {
                                Image(systemName: "livephoto").font(.system(size: 11)).foregroundStyle(.white)
                            }
                            Spacer(minLength: 0)
                            if record.isVideo {
                                HStack(spacing: 2) {
                                    Image(systemName: "play.fill").font(.system(size: 9))
                                    Text("视频").font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(Color.black.opacity(0.55), in: Capsule())
                            }
                        }
                        .padding(6)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
    }
}

private struct PhotoTileCell: View {
    let record: PhotoAssetRecord
    let drive: Drive
    let columnCount: Int
    let allowFull: Bool
    let budgetMB: Int

    var body: some View {
        let aspect: CGFloat = columnCount == 1 ? 4.0 / 3.0 : 1.0
        let corner: CGFloat = columnCount <= 2 ? 14 : 4

        Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                ZStack(alignment: .bottomLeading) {
                    RemoteThumbImage(item: record.entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB, contentMode: .fill)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()

                    // Subtle bottom readability gradient for badges
                    if record.isVideo || record.isLivePhoto || record.isFavorite || columnCount == 1 {
                        LinearGradient(
                            colors: [Color.clear, Color.black.opacity(0.45)],
                            startPoint: .center,
                            endPoint: .bottom
                        )
                        .allowsHitTesting(false)
                    }

                    HStack(spacing: 4) {
                        if record.isFavorite {
                            Image(systemName: "heart.fill")
                                .font(.system(size: columnCount >= 4 ? 10 : 12))
                                .foregroundStyle(.white)
                        }
                        if record.isLivePhoto {
                            Image(systemName: "livephoto")
                                .font(.system(size: columnCount >= 4 ? 10 : 12))
                                .foregroundStyle(.white)
                        }
                        if columnCount == 1 {
                            Text(record.name)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if record.isVideo {
                            HStack(spacing: 2) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: columnCount >= 4 ? 8 : 10))
                                if columnCount <= 3 {
                                    Text("视频")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(Color.black.opacity(0.55), in: Capsule())
                        }
                    }
                    .padding(columnCount >= 4 ? 4 : 7)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .contentShape(Rectangle())
    }
}
