import SwiftUI
import UIKit

struct FileBrowserView: View {
    let drive: Drive
    let path: String
    @Binding var albumRoot: String

    @AppStorage("fileViewMode") private var viewMode: String = "grid"
    @AppStorage("fileSortOption") private var sortOptionRaw: String = FileSortOption.name.rawValue
    @AppStorage("fileSortDescending") private var sortDescending: Bool = false
    @AppStorage("hideSidecars") private var hideSidecars: Bool = true
    @AppStorage("thumbBudgetMB") private var thumbBudgetMB: Int = 256
    @AppStorage("allowFullThumb") private var allowFullThumb: Bool = true

    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var rawEntries: [Entry] = []
    @State private var total = 0
    @State private var nextPage = 1
    @State private var isLoading = false
    @State private var errorMessage: String?

    @State private var searchText = ""
    @State private var serverSearchResults: [Entry]?
    @State private var isSearchingServer = false

    @State private var playingVideo: Entry?
    @State private var photoLaunch: PhotoLaunch?
    @State private var quickLookItem: ShareItem?
    @State private var shareItem: ShareItem?
    @State private var detailEntry: Entry?

    @State private var downloadFileName = ""
    @State private var downloadProgress: Double?
    @State private var downloadTask: Task<Void, Never>?
    @State private var toastMessage: String?

    struct PhotoLaunch: Identifiable {
        let id = UUID()
        let items: [PhotoAssetRecord]
        let index: Int
    }

    private var sortOption: FileSortOption {
        FileSortOption(rawValue: sortOptionRaw) ?? .name
    }

    private var activeSourceEntries: [Entry] {
        if let results = serverSearchResults, !searchText.isEmpty {
            return results
        }
        return rawEntries
    }

    private var analysis: MobileSidecarAnalysis {
        MobileSidecarAnalysis.analyze(activeSourceEntries, enabled: true, hideMatchedSidecars: hideSidecars)
    }

    private var displayedEntries: [Entry] {
        let base = analysis.visibleItems
        let filtered: [Entry]
        if searchText.isEmpty || serverSearchResults != nil {
            filtered = base
        } else {
            let q = searchText.lowercased()
            filtered = base.filter { $0.name.lowercased().contains(q) }
        }
        return MobileSidecarAnalysis.sort(filtered, by: sortOption, descending: sortDescending)
    }

    private var folderTitle: String {
        if path == "/" { return drive.siteName }
        return (path as NSString).lastPathComponent
    }

    private var gridColumns: [GridItem] {
        let minWidth: CGFloat = sizeClass == .regular ? 168 : 152
        return [GridItem(.adaptive(minimum: minWidth), spacing: 12)]
    }

    var body: some View {
        ZStack {
            AmbientGlassBackdrop()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Header status & sidecar summary pill
                    headerStrip

                    if let err = errorMessage {
                        errorCard(err)
                    } else if displayedEntries.isEmpty && !isLoading {
                        emptyFolderCard
                    } else if viewMode == "grid" {
                        gridContent
                    } else {
                        listContent
                    }

                    if rawEntries.count < total && serverSearchResults == nil {
                        Button {
                            Task { await loadPage(refresh: false) }
                        } label: {
                            HStack(spacing: 8) {
                                if isLoading { ProgressView().controlSize(.small) }
                                Text("加载更多（已显示 \(rawEntries.count) / \(total)）")
                                    .font(.subheadline.weight(.medium))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .liquidGlassCapsule()
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                    }
                }
                .padding(.vertical, 10)
                .padding(.bottom, 84)
            }
            .refreshable {
                serverSearchResults = nil
                await loadPage(refresh: true)
            }

            // Floating download / toast HUD
            VStack(spacing: 10) {
                Spacer()
                if let prog = downloadProgress {
                    DownloadProgressBanner(fileName: downloadFileName, progress: prog) {
                        downloadTask?.cancel()
                        downloadProgress = nil
                    }
                }
                if let msg = toastMessage {
                    Text(msg)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .liquidGlassCapsule(interactive: false)
                }
            }
            .padding(.bottom, 16)
        }
        .navigationTitle(folderTitle)
        .navigationBarTitleDisplayMode(path == "/" ? .large : .inline)
        .searchable(text: $searchText, prompt: "筛选当前目录或云端搜索")
        .onSubmit(of: .search) {
            runServerSearch()
        }
        .onChange(of: searchText) { _, newVal in
            if newVal.isEmpty { serverSearchResults = nil }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Grid / List instant toggle
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        viewMode = (viewMode == "grid") ? "list" : "grid"
                    }
                } label: {
                    Image(systemName: viewMode == "grid" ? "list.bullet" : "square.grid.2x2")
                }

                // Sort & Folder Options Menu
                Menu {
                    Section("排序方式") {
                        ForEach(FileSortOption.allCases) { opt in
                            Button {
                                if sortOption == opt {
                                    sortDescending.toggle()
                                } else {
                                    sortOptionRaw = opt.rawValue
                                    sortDescending = (opt == .modified || opt == .size)
                                }
                            } label: {
                                let suffix = sortOption == opt ? (sortDescending ? " ↓" : " ↑") : ""
                                Label(opt.rawValue + suffix, systemImage: sortOption == opt ? "checkmark" : "arrow.up.arrow.down")
                            }
                        }
                    }

                    Section("视图与附属文件") {
                        Toggle(isOn: $hideSidecars) {
                            Label("智能隐藏视频 NFO / 海报 / Thumb", systemImage: "eye.slash")
                        }
                    }

                    Section("当前目录操作") {
                        if path != "/" {
                            Button {
                                setAsPhotoAlbum(path)
                            } label: {
                                Label(albumRoot == path ? "已是时光相册目录" : "将当前目录设为时光相册", systemImage: "photo.on.rectangle")
                            }
                        }
                        Button {
                            Task { await loadPage(refresh: true) }
                        } label: {
                            Label("强制刷新云端列表", systemImage: "arrow.clockwise")
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down.circle")
                }
            }
        }
        .task(id: "\(drive.siteID)|\(path)") {
            await initialLoad()
        }
        .onDisappear {
            downloadTask?.cancel()
        }
        .fullScreenCover(item: $playingVideo) { video in
            DirectVideoPlayerSheet(entry: video, drive: drive)
        }
        .fullScreenCover(item: $photoLaunch) { launch in
            PhotoPagerSheet(items: launch.items, initialIndex: launch.index, drive: drive)
        }
        .sheet(item: $quickLookItem) { item in
            QuickLookSheet(url: item.url)
                .ignoresSafeArea()
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .sheet(item: $detailEntry) { entry in
            FileDetailSheet(
                entry: entry,
                drive: drive,
                onDownload: {
                    detailEntry = nil
                    downloadAndShare(entry)
                },
                onCopyLink: {
                    UIPasteboard.general.string = entry.proxy(drive.base).absoluteString
                    showToast("已复制访问直链")
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(.ultraThinMaterial)
        }
    }

    // MARK: - Subviews

    private var headerStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("\(displayedEntries.count) 项 · \(sortOption.rawValue)\(sortDescending ? "↓" : "↑")", systemImage: drive.isLocal ? "iphone" : "server.rack")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Spacer()

                if !searchText.isEmpty && serverSearchResults == nil {
                    Button {
                        runServerSearch()
                    } label: {
                        if isSearchingServer {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("全盘搜索", systemImage: "magnifyingglass")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if albumRoot == path && path != "/" {
                    Label("时光相册", systemImage: "photo.stack.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 16)

            if analysis.hiddenCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .foregroundStyle(.tint)
                    Text(hideSidecars
                         ? "已为视频自动加载海报封面并隐藏 \(analysis.hiddenCount) 个 NFO/Thumb 附属文件"
                         : "当前已显示全部 \(analysis.hiddenCount) 个附属文件")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(hideSidecars ? "显示" : "隐藏") {
                        withAnimation { hideSidecars.toggle() }
                    }
                    .font(.caption2.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .liquidGlassCard(cornerRadius: 12)
                .padding(.horizontal, 14)
            }
        }
    }

    private var gridContent: some View {
        LazyVGrid(columns: gridColumns, spacing: 12) {
            ForEach(displayedEntries) { entry in
                if entry.is_dir {
                    NavigationLink {
                        FileBrowserView(drive: drive, path: entry.id, albumRoot: $albumRoot)
                    } label: {
                        FileGridCard(
                            entry: entry,
                            posterEntry: nil,
                            drive: drive,
                            isAlbumRoot: albumRoot == entry.id,
                            allowFull: allowFullThumb,
                            budgetMB: thumbBudgetMB
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu { folderContextMenu(for: entry) }
                } else {
                    Button {
                        openFile(entry)
                    } label: {
                        FileGridCard(
                            entry: entry,
                            posterEntry: analysis.posterByVideoID[entry.id],
                            drive: drive,
                            isAlbumRoot: false,
                            allowFull: allowFullThumb,
                            budgetMB: thumbBudgetMB
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu { fileContextMenu(for: entry) }
                }
            }
        }
        .padding(.horizontal, 14)
    }

    private var listContent: some View {
        LazyVStack(spacing: 8) {
            ForEach(displayedEntries) { entry in
                if entry.is_dir {
                    NavigationLink {
                        FileBrowserView(drive: drive, path: entry.id, albumRoot: $albumRoot)
                    } label: {
                        FileListRow(
                            entry: entry,
                            posterEntry: nil,
                            drive: drive,
                            isAlbumRoot: albumRoot == entry.id,
                            allowFull: allowFullThumb,
                            budgetMB: thumbBudgetMB
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu { folderContextMenu(for: entry) }
                } else {
                    Button {
                        openFile(entry)
                    } label: {
                        FileListRow(
                            entry: entry,
                            posterEntry: analysis.posterByVideoID[entry.id],
                            drive: drive,
                            isAlbumRoot: false,
                            allowFull: allowFullThumb,
                            budgetMB: thumbBudgetMB
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu { fileContextMenu(for: entry) }
                }
            }
        }
        .padding(.horizontal, 14)
    }

    @ViewBuilder
    private func fileContextMenu(for entry: Entry) -> some View {
        Button { openFile(entry) } label: {
            Label(entry.video ? "立即在线播放" : (entry.photo ? "查看大图" : "快速预览 (Quick Look)"),
                  systemImage: entry.video ? "play.fill" : (entry.photo ? "photo" : "eye"))
        }
        Button { downloadAndShare(entry) } label: {
            Label("下载并保存 / 共享", systemImage: "square.and.arrow.down")
        }
        Button { detailEntry = entry } label: {
            Label("查看文件详情", systemImage: "info.circle")
        }
        Button {
            UIPasteboard.general.string = entry.proxy(drive.base).absoluteString
            showToast("已复制直链")
        } label: {
            Label("复制访问直链", systemImage: "link")
        }
    }

    @ViewBuilder
    private func folderContextMenu(for entry: Entry) -> some View {
        Button { setAsPhotoAlbum(entry.id) } label: {
            Label("设为时光相册目录", systemImage: "photo.stack")
        }
        Button { detailEntry = entry } label: {
            Label("查看目录详情", systemImage: "info.circle")
        }
    }

    private func errorCard(_ err: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text("读取目录失败")
                .font(.headline)
            Text(err)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("重新加载") { Task { await loadPage(refresh: true) } }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .liquidGlassCard(cornerRadius: 20)
        .padding(.horizontal, 16)
    }

    private var emptyFolderCard: some View {
        VStack(spacing: 10) {
            Image(systemName: path == "/" ? "externaldrive.badge.plus" : "folder")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text(path == "/" ? "暂无已挂载的存储" : "此文件夹为空")
                .font(.headline)
            if path == "/" && drive.isLocal {
                Text("请前往「设置」→「管理存储与 Crypt」添加网盘或加密存储后下拉刷新。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .liquidGlassCard(cornerRadius: 20)
        .padding(.horizontal, 16)
    }

    // MARK: - Actions

    private func initialLoad() async {
        // Instant warm cache from SQLite
        if let cached = await MobileDatabase.shared.loadDirectory(siteID: drive.siteID, path: path), !cached.isEmpty {
            rawEntries = cached
            total = cached.count
        }
        await loadPage(refresh: true)
    }

    private func loadPage(refresh: Bool) async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        let targetPage = refresh ? 1 : nextPage
        do {
            let page = try await drive.list(path, page: targetPage, refresh: refresh)
            let items = page.content ?? []
            if refresh {
                rawEntries = items
            } else {
                let existing = Set(rawEntries.map(\.id))
                rawEntries.append(contentsOf: items.filter { !existing.contains($0.id) })
            }
            total = page.total
            nextPage = targetPage + 1
            await MobileDatabase.shared.saveDirectory(siteID: drive.siteID, path: path, entries: rawEntries)
        } catch {
            if !Task.isCancelled {
                MobileDiagnostics.shared.error("Files", "List failed for \(path): \(error.localizedDescription)")
                if rawEntries.isEmpty { errorMessage = error.localizedDescription }
                else { showToast("刷新失败：\(error.localizedDescription)") }
            }
        }
        isLoading = false
    }

    private func runServerSearch() {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { serverSearchResults = nil; return }
        isSearchingServer = true
        Task {
            do {
                let res = try await drive.search(parent: path, keywords: kw)
                await MainActor.run {
                    serverSearchResults = res
                    isSearchingServer = false
                }
            } catch {
                await MainActor.run {
                    isSearchingServer = false
                    showToast("云端搜索失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func openFile(_ entry: Entry) {
        if entry.video {
            // Instant native streaming playback on tap!
            playingVideo = entry
            return
        }
        if entry.photo {
            // Open swipeable PhotoPager across all photos in this folder!
            let folderPhotos = displayedEntries.filter { !$0.is_dir && $0.photo }
            let records = folderPhotos.map { e in
                PhotoAssetRecord(
                    id: "\(drive.siteID)::\(e.id)",
                    siteID: drive.siteID,
                    sourcePath: path,
                    remotePath: e.id,
                    parentDir: e.folder,
                    name: e.name,
                    size: e.size,
                    isVideo: false,
                    isLivePhoto: false,
                    takenAt: e.bestCaptureDate,
                    modified: e.modified,
                    sign: e.sign,
                    thumb: e.thumb,
                    pairedVideoPath: nil,
                    pairedVideoSign: nil,
                    isFavorite: false,
                    exif: ExifInfo()
                )
            }
            let idx = folderPhotos.firstIndex(where: { $0.id == entry.id }) ?? 0
            photoLaunch = PhotoLaunch(items: records, index: idx)
            return
        }
        // Documents, PDFs, Office, Audio, Text -> stream to temp file & open iOS Quick Look!
        downloadForQuickLook(entry)
    }

    private func downloadForQuickLook(_ entry: Entry) {
        downloadTask?.cancel()
        downloadFileName = entry.name
        downloadProgress = 0.01
        downloadTask = Task {
            do {
                let url = try await drive.downloadToFile(entry: entry) { p in
                    Task { @MainActor in downloadProgress = p }
                }
                await MainActor.run {
                    downloadProgress = nil
                    quickLookItem = ShareItem(url: url)
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        downloadProgress = nil
                        showToast("预览下载失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func downloadAndShare(_ entry: Entry) {
        downloadTask?.cancel()
        downloadFileName = entry.name
        downloadProgress = 0.01
        downloadTask = Task {
            do {
                let url = try await drive.downloadToFile(entry: entry) { p in
                    Task { @MainActor in downloadProgress = p }
                }
                await MainActor.run {
                    downloadProgress = nil
                    shareItem = ShareItem(url: url)
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        downloadProgress = nil
                        showToast("下载失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private func setAsPhotoAlbum(_ dirPath: String) {
        albumRoot = dirPath
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        showToast("已将「\((dirPath as NSString).lastPathComponent)」设为时光相册")
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            if toastMessage == msg { toastMessage = nil }
        }
    }
}

// MARK: - Liquid Glass Grid Card & List Row Components

private struct FileGridCard: View {
    let entry: Entry
    let posterEntry: Entry?
    let drive: Drive
    let isAlbumRoot: Bool
    let allowFull: Bool
    let budgetMB: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Visual Cover Area (16:11 aspect for crisp thumbnails & posters)
            Color.clear
                .aspectRatio(1.38, contentMode: .fit)
                .overlay {
                    coverMedia
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 4) {
                    if entry.is_dir {
                        Text(isAlbumRoot ? "时光相册目录" : "文件夹")
                            .foregroundStyle(isAlbumRoot ? Color.accentColor : Color.secondary)
                    } else {
                        Text(formatByteCount(entry.size))
                            .foregroundStyle(.secondary)
                        if !entry.ext.isEmpty {
                            Text("· \(entry.ext.uppercased())")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption2)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
        }
        .padding(8)
        .liquidGlassCard(cornerRadius: 18)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private var coverMedia: some View {
        if entry.is_dir {
            ZStack {
                LinearGradient(
                    colors: [Color.blue.opacity(0.18), Color.cyan.opacity(0.10)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: isAlbumRoot ? "photo.stack.fill" : "folder.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(
                        LinearGradient(colors: [Color.blue, Color.cyan], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
            }
        } else if let poster = posterEntry {
            // Smart poster cover matched from same-stem -poster / -thumb / .nfo+.jpg!
            ZStack(alignment: .bottomTrailing) {
                RemoteThumbImage(item: poster, drive: drive, allowFull: true, budgetMB: budgetMB, contentMode: .fill)
                videoPlayBadge
            }
        } else if entry.video {
            ZStack(alignment: .bottomTrailing) {
                RemoteThumbImage(item: entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB, contentMode: .fill)
                videoPlayBadge
            }
        } else if entry.photo {
            RemoteThumbImage(item: entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB, contentMode: .fill)
        } else {
            ZStack {
                fileCategoryColor(entry.category).opacity(0.12)
                VStack(spacing: 6) {
                    Image(systemName: fileCategoryIcon(entry.category))
                        .font(.system(size: 32))
                        .foregroundStyle(fileCategoryColor(entry.category))
                    if !entry.ext.isEmpty {
                        Text(entry.ext.uppercased())
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(fileCategoryColor(entry.category))
                    }
                }
            }
        }
    }

    private var videoPlayBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "play.fill").font(.system(size: 9))
            Text("播放").font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(Color.black.opacity(0.62), in: Capsule())
        .padding(7)
    }
}

private struct FileListRow: View {
    let entry: Entry
    let posterEntry: Entry?
    let drive: Drive
    let isAlbumRoot: Bool
    let allowFull: Bool
    let budgetMB: Int

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if entry.is_dir {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.blue.opacity(0.14))
                        Image(systemName: isAlbumRoot ? "photo.stack.fill" : "folder.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                    }
                } else if let poster = posterEntry {
                    RemoteThumbImage(item: poster, drive: drive, allowFull: true, budgetMB: budgetMB)
                } else if entry.photo || entry.video {
                    RemoteThumbImage(item: entry, drive: drive, allowFull: allowFull, budgetMB: budgetMB)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(fileCategoryColor(entry.category).opacity(0.14))
                        Image(systemName: fileCategoryIcon(entry.category))
                            .font(.title3)
                            .foregroundStyle(fileCategoryColor(entry.category))
                    }
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(entry.is_dir ? (isAlbumRoot ? "时光相册目录" : "文件夹") : formatByteCount(entry.size))
                    if let mod = entry.modified, mod.count >= 10 {
                        Text("· \(String(mod.prefix(10)))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: entry.is_dir ? "chevron.right" : (entry.video ? "play.circle.fill" : "ellipsis"))
                .font(entry.video ? .title3 : .caption)
                .foregroundStyle(entry.video ? Color.accentColor : Color.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .liquidGlassCard(cornerRadius: 16)
    }
}

private struct FileDetailSheet: View {
    let entry: Entry
    let drive: Drive
    let onDownload: () -> Void
    let onCopyLink: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("基本属性") {
                    LabeledContent("名称", value: entry.name)
                    LabeledContent("类型", value: entry.category.rawValue)
                    if !entry.is_dir {
                        LabeledContent("大小", value: formatByteCount(entry.size))
                    }
                    if let mod = entry.modified, !mod.isEmpty {
                        LabeledContent("修改时间", value: String(mod.prefix(19)).replacingOccurrences(of: "T", with: " "))
                    }
                    if let p = entry.provider, !p.isEmpty {
                        LabeledContent("存储驱动", value: p)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("完整路径").font(.caption).foregroundStyle(.secondary)
                        Text(entry.id).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                if !entry.is_dir {
                    Section("快捷操作") {
                        Button(action: onDownload) {
                            Label("下载并保存 / 共享", systemImage: "square.and.arrow.down")
                        }
                        Button(action: onCopyLink) {
                            Label("复制访问直链", systemImage: "link")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("文件详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private func fileCategoryIcon(_ cat: MobileFileCategory) -> String {
    switch cat {
    case .folder: return "folder.fill"
    case .video: return "film.fill"
    case .photo: return "photo.fill"
    case .audio: return "music.note"
    case .document: return "doc.text.fill"
    case .archive: return "archivebox.fill"
    case .other: return "doc.fill"
    }
}

private func fileCategoryColor(_ cat: MobileFileCategory) -> Color {
    switch cat {
    case .folder: return .blue
    case .video: return .purple
    case .photo: return .pink
    case .audio: return .orange
    case .document: return .teal
    case .archive: return .brown
    case .other: return .gray
    }
}
