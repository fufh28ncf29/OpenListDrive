import SwiftUI
import UIKit
import AVKit
import AVFoundation

/// Helper to create an authenticated AVPlayer for both Local and Remote OpenList streaming URLs.
func makeAuthenticatedAVPlayer(entry: Entry, drive: Drive) -> AVPlayer {
    let url = entry.proxy(drive.base)
    var options: [String: Any] = [:]
    if !drive.token.isEmpty {
        options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": drive.token]
    }
    let asset = AVURLAsset(url: url, options: options)
    let item = AVPlayerItem(asset: asset)
    return AVPlayer(playerItem: item)
}

/// Standalone full-screen native video player (used when tapping a video directly in File Browser).
struct DirectVideoPlayerSheet: View {
    let entry: Entry
    let drive: Drive
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var shareItem: ShareItem?
    @State private var downloadProgress: Double?
    @State private var downloadTask: Task<Void, Never>?
    @State private var errorToast: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else {
                ProgressView("正在缓冲视频...")
                    .tint(.white)
                    .foregroundStyle(.white)
            }

            // Floating Liquid Glass top bar
            VStack {
                HStack(spacing: 12) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .liquidGlassCircle()
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(formatByteCount(entry.size))
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .liquidGlassCapsule(interactive: false)

                    Spacer()

                    Button { startDownload() } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .liquidGlassCircle()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                Spacer()

                if let prog = downloadProgress {
                    DownloadProgressBanner(fileName: entry.name, progress: prog) {
                        downloadTask?.cancel()
                        downloadProgress = nil
                    }
                    .padding(.bottom, 28)
                }
                if let err = errorToast {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule(interactive: false)
                        .padding(.bottom, 24)
                }
            }
        }
        .onAppear {
            let p = makeAuthenticatedAVPlayer(entry: entry, drive: drive)
            player = p
            p.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
            downloadTask?.cancel()
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    private func startDownload() {
        downloadTask?.cancel()
        downloadProgress = 0.01
        errorToast = nil
        downloadTask = Task {
            do {
                let localURL = try await drive.downloadToFile(entry: entry) { p in
                    Task { @MainActor in downloadProgress = p }
                }
                await MainActor.run {
                    downloadProgress = nil
                    shareItem = ShareItem(url: localURL)
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        downloadProgress = nil
                        errorToast = error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - Apple Photos-Grade Lightbox (UIPageViewController + UIScrollView Pinch Zoom + EXIF Inspector)

struct PhotoPagerSheet: View {
    let items: [PhotoAssetRecord]
    let initialIndex: Int
    let drive: Drive
    var onToggleFavorite: ((String, Bool) -> Void)? = nil
    var onUpdateExif: ((String, ExifInfo) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var currentIndex: Int
    @State private var showHUD = true
    @State private var showInspector = false
    @State private var playLivePhoto = false
    @State private var favOverrides: [String: Bool] = [:]
    @State private var exifOverrides: [String: ExifInfo] = [:]
    @State private var isFetchingExif = false
    @State private var downloadProgress: Double?
    @State private var downloadTask: Task<Void, Never>?
    @State private var shareItem: ShareItem?
    @State private var toastMessage: String?

    init(items: [PhotoAssetRecord], initialIndex: Int, drive: Drive,
         onToggleFavorite: ((String, Bool) -> Void)? = nil,
         onUpdateExif: ((String, ExifInfo) -> Void)? = nil) {
        self.items = items
        self.initialIndex = max(0, min(initialIndex, max(0, items.count - 1)))
        self.drive = drive
        self.onToggleFavorite = onToggleFavorite
        self.onUpdateExif = onUpdateExif
        _currentIndex = State(initialValue: max(0, min(initialIndex, max(0, items.count - 1))))
    }

    private var current: PhotoAssetRecord? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    private var currentIsFavorite: Bool {
        guard let c = current else { return false }
        return favOverrides[c.id] ?? c.isFavorite
    }

    private var currentExif: ExifInfo {
        guard let c = current else { return ExifInfo() }
        return exifOverrides[c.id] ?? c.exif
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black.ignoresSafeArea()

                if !items.isEmpty {
                    NativePhotoPager(
                        items: items,
                        currentIndex: $currentIndex,
                        drive: drive,
                        playLivePhoto: $playLivePhoto,
                        onSingleTap: {
                            withAnimation(.easeInOut(duration: 0.2)) { showHUD.toggle() }
                        },
                        onPullDownDismiss: { dismiss() }
                    )
                    .ignoresSafeArea()
                }

                // Floating Liquid Glass HUD Overlay
                if showHUD, let current {
                    VStack {
                        // Top bar
                        HStack(spacing: 10) {
                            Button { dismiss() } label: {
                                Image(systemName: "xmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .liquidGlassCircle()
                            }

                            VStack(alignment: .leading, spacing: 1) {
                                Text(current.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text("\(currentIndex + 1) / \(items.count) · \(Self.dateText(currentExif.takenAt ?? current.takenAt))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .liquidGlassCapsule(interactive: false)

                            Spacer()

                            Button {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                                    showInspector.toggle()
                                }
                                loadExifIfNeeded(for: current)
                            } label: {
                                Image(systemName: showInspector ? "info.circle.fill" : "info.circle")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .liquidGlassCircle()
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)

                        Spacer()

                        if let prog = downloadProgress {
                            DownloadProgressBanner(fileName: current.name, progress: prog) {
                                downloadTask?.cancel()
                                downloadProgress = nil
                            }
                            .padding(.bottom, 10)
                        }

                        if let msg = toastMessage {
                            Text(msg)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .liquidGlassCapsule(interactive: false)
                                .padding(.bottom, 8)
                        }

                        // Bottom Liquid Glass Action Dock
                        HStack(spacing: 22) {
                            Button { toggleFavorite(for: current) } label: {
                                Image(systemName: currentIsFavorite ? "heart.fill" : "heart")
                                    .font(.title3)
                                    .foregroundStyle(currentIsFavorite ? Color.pink : Color.white)
                            }

                            if current.isLivePhoto && current.pairedVideoEntry != nil {
                                Button { playLivePhoto.toggle() } label: {
                                    Label(playLivePhoto ? "照片" : "实况", systemImage: "livephoto")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(playLivePhoto ? Color.yellow : Color.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.white.opacity(playLivePhoto ? 0.22 : 0.10), in: Capsule())
                                }
                            }

                            Button {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                                    showInspector.toggle()
                                }
                                loadExifIfNeeded(for: current)
                            } label: {
                                Image(systemName: "camera.aperture")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                            }

                            Button { startDownload(for: current) } label: {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .liquidGlassCapsule()
                        .padding(.bottom, 18)
                    }
                    .transition(.opacity)
                }
            }
            .onChange(of: currentIndex) { _, _ in
                playLivePhoto = false
                if showInspector, let c = current {
                    loadExifIfNeeded(for: c)
                }
            }

            // On iPad mini / unfolded iPhone Duo (.regular width), show EXIF inspector side-by-side!
            if showInspector && sizeClass == .regular, let current {
                PhotoInspectorContent(
                    record: current,
                    exif: currentExif,
                    isLoadingExif: isFetchingExif,
                    onCopyLink: { copyDirectLink(for: current) },
                    onDownload: { startDownload(for: current) },
                    onClose: { withAnimation { showInspector = false } }
                )
                .frame(width: 340)
                .background(.regularMaterial)
                .transition(.move(edge: .trailing))
            }
        }
        .sheet(isPresented: Binding(
            get: { showInspector && sizeClass != .regular },
            set: { showInspector = $0 }
        )) {
            if let current {
                PhotoInspectorContent(
                    record: current,
                    exif: currentExif,
                    isLoadingExif: isFetchingExif,
                    onCopyLink: { copyDirectLink(for: current) },
                    onDownload: { startDownload(for: current) },
                    onClose: { showInspector = false }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.ultraThinMaterial)
            }
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .onDisappear {
            downloadTask?.cancel()
        }
    }

    private func toggleFavorite(for record: PhotoAssetRecord) {
        Task {
            let next = await MobileDatabase.shared.toggleFavorite(id: record.id)
            await MainActor.run {
                favOverrides[record.id] = next
                onToggleFavorite?(record.id, next)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
    }

    private func loadExifIfNeeded(for record: PhotoAssetRecord) {
        guard !record.isVideo else { return }
        let existing = exifOverrides[record.id] ?? record.exif
        guard existing.width == 0 && existing.cameraModel == nil && !existing.hasGPS else { return }
        isFetchingExif = true
        Task {
            let fetched = await Images.shared.fetchExif(record.entry, drive: drive)
            if let fetched {
                await MobileDatabase.shared.updatePhotoExif(id: record.id, exif: fetched)
                await MainActor.run {
                    exifOverrides[record.id] = fetched
                    onUpdateExif?(record.id, fetched)
                    isFetchingExif = false
                }
            } else {
                await MainActor.run { isFetchingExif = false }
            }
        }
    }

    private func startDownload(for record: PhotoAssetRecord) {
        downloadTask?.cancel()
        downloadProgress = 0.01
        toastMessage = nil
        downloadTask = Task {
            do {
                let url = try await drive.downloadToFile(entry: record.entry) { p in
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
                        toastMessage = "下载失败：\(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func copyDirectLink(for record: PhotoAssetRecord) {
        UIPasteboard.general.string = record.entry.proxy(drive.base).absoluteString
        toastMessage = "已复制访问直链"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if toastMessage == "已复制访问直链" { toastMessage = nil }
        }
    }

    private static func dateText(_ date: Date) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "未知日期" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
}

// MARK: - Native UIPageViewController Pager + UIScrollView Continuous Pinch Zoom

private struct NativePhotoPager: UIViewControllerRepresentable {
    let items: [PhotoAssetRecord]
    @Binding var currentIndex: Int
    let drive: Drive
    @Binding var playLivePhoto: Bool
    let onSingleTap: () -> Void
    let onPullDownDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 18]
        )
        pager.view.backgroundColor = .black
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        if items.indices.contains(currentIndex) {
            let vc = context.coordinator.makePage(at: currentIndex)
            pager.setViewControllers([vc], direction: .forward, animated: false)
        }
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        if let active = pager.viewControllers?.first as? PhotoSlideViewController {
            if active.index == currentIndex {
                active.setLivePhotoPlaying(playLivePhoto)
            } else if items.indices.contains(currentIndex) {
                let dir: UIPageViewController.NavigationDirection = currentIndex > active.index ? .forward : .reverse
                let vc = context.coordinator.makePage(at: currentIndex)
                pager.setViewControllers([vc], direction: dir, animated: true)
            }
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: NativePhotoPager
        init(_ parent: NativePhotoPager) { self.parent = parent }

        func makePage(at index: Int) -> PhotoSlideViewController {
            PhotoSlideViewController(
                index: index,
                record: parent.items[index],
                drive: parent.drive,
                onSingleTap: parent.onSingleTap,
                onPullDownDismiss: parent.onPullDownDismiss
            )
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let cur = viewController as? PhotoSlideViewController, cur.index > 0 else { return nil }
            return makePage(at: cur.index - 1)
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let cur = viewController as? PhotoSlideViewController, cur.index + 1 < parent.items.count else { return nil }
            return makePage(at: cur.index + 1)
        }

        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            if completed, let cur = pageViewController.viewControllers?.first as? PhotoSlideViewController {
                parent.currentIndex = cur.index
            }
        }
    }
}

/// Single slide inside UIPageViewController: supports UIScrollView 1x–5x pinch zoom, double-tap zoom, pull-down dismiss, Live Photo & Video.
private final class PhotoSlideViewController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let index: Int
    let record: PhotoAssetRecord
    let drive: Drive
    let onSingleTap: () -> Void
    let onPullDownDismiss: () -> Void

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let errorLabel = UILabel()
    private var loadTask: Task<Void, Never>?
    private var playerController: AVPlayerViewController?
    private var livePlayerLayer: AVPlayerLayer?
    private var livePlayer: AVPlayer?

    init(index: Int, record: PhotoAssetRecord, drive: Drive,
         onSingleTap: @escaping () -> Void, onPullDownDismiss: @escaping () -> Void) {
        self.index = index
        self.record = record
        self.drive = drive
        self.onSingleTap = onSingleTap
        self.onPullDownDismiss = onPullDownDismiss
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        if record.isVideo {
            setupVideoSlide()
        } else {
            setupPhotoSlide()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        playerController?.player?.pause()
        stopLivePhoto()
    }

    deinit {
        loadTask?.cancel()
        playerController?.player?.pause()
        livePlayer?.pause()
    }

    private func setupVideoSlide() {
        let avVC = AVPlayerViewController()
        avVC.player = makeAuthenticatedAVPlayer(entry: record.entry, drive: drive)
        avVC.view.backgroundColor = .black
        addChild(avVC)
        avVC.view.frame = view.bounds
        avVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(avVC.view)
        avVC.didMove(toParent: self)
        playerController = avVC
        avVC.player?.play()
    }

    private func setupPhotoSlide() {
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.frame = scrollView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.addSubview(imageView)

        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        errorLabel.textColor = .secondaryLabel
        errorLabel.font = .preferredFont(forTextStyle: .footnote)
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            errorLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24)
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        let panDown = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        panDown.delegate = self
        view.addGestureRecognizer(panDown)

        loadImage()
    }

    private func loadImage() {
        spinner.startAnimating()
        loadTask = Task { [weak self] in
            guard let self else { return }
            // Step 1: instant cached thumbnail placeholder while high-res loads
            if let thumb = try? await Images.shared.loadThumb(record.entry, drive: drive, allowFull: false) {
                await MainActor.run {
                    if self.imageView.image == nil { self.imageView.image = thumb }
                }
            }
            // Step 2: full high-resolution decode (up to 2800px, 48 MiB cap)
            do {
                let full = try await Images.shared.loadFullImage(record.entry, drive: drive)
                await MainActor.run {
                    self.spinner.stopAnimating()
                    self.imageView.image = full
                    self.errorLabel.isHidden = true
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run {
                        self.spinner.stopAnimating()
                        if self.imageView.image == nil {
                            self.errorLabel.text = "加载原图失败\n\(error.localizedDescription)"
                            self.errorLabel.isHidden = false
                        }
                    }
                }
            }
        }
    }

    func setLivePhotoPlaying(_ playing: Bool) {
        guard !record.isVideo, let mov = record.pairedVideoEntry else { return }
        if playing {
            guard livePlayer == nil else { return }
            let p = makeAuthenticatedAVPlayer(entry: mov, drive: drive)
            let layer = AVPlayerLayer(player: p)
            layer.videoGravity = .resizeAspect
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            livePlayer = p
            livePlayerLayer = layer
            p.play()
        } else {
            stopLivePhoto()
        }
    }

    private func stopLivePhoto() {
        livePlayer?.pause()
        livePlayer = nil
        livePlayerLayer?.removeFromSuperlayer()
        livePlayerLayer = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        livePlayerLayer?.frame = view.bounds
        if scrollView.zoomScale <= 1.01 {
            imageView.frame = scrollView.bounds
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let offsetX = max((scrollView.bounds.width - scrollView.contentSize.width) * 0.5, 0)
        let offsetY = max((scrollView.bounds.height - scrollView.contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(
            x: scrollView.contentSize.width * 0.5 + offsetX,
            y: scrollView.contentSize.height * 0.5 + offsetY
        )
    }

    @objc private func handleSingleTap() { onSingleTap() }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let targetScale: CGFloat = 2.6
            let w = scrollView.bounds.width / targetScale
            let h = scrollView.bounds.height / targetScale
            let rect = CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h)
            scrollView.zoom(to: rect, animated: true)
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard scrollView.zoomScale <= 1.02 else { return false }
        let v = pan.velocity(in: view)
        return v.y > 0 && abs(v.y) > abs(v.x) * 1.4
    }

    @objc private func handleDismissPan(_ pan: UIPanGestureRecognizer) {
        let trans = pan.translation(in: view)
        switch pan.state {
        case .changed:
            let y = max(0, trans.y)
            scrollView.transform = CGAffineTransform(translationX: 0, y: y)
            view.backgroundColor = UIColor.black.withAlphaComponent(max(0.25, 1.0 - y / 380.0))
        case .ended, .cancelled:
            if trans.y > 110 || pan.velocity(in: view).y > 700 {
                onPullDownDismiss()
            } else {
                UIView.animate(withDuration: 0.25) {
                    self.scrollView.transform = .identity
                    self.view.backgroundColor = .black
                }
            }
        default: break
        }
    }
}

// MARK: - EXIF & GPS Metadata Inspector View

private struct PhotoInspectorContent: View {
    let record: PhotoAssetRecord
    let exif: ExifInfo
    let isLoadingExif: Bool
    let onCopyLink: () -> Void
    let onDownload: () -> Void
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("文件信息") {
                    LabeledContent("文件名", value: record.name)
                    LabeledContent("类型", value: record.isLivePhoto ? "实况照片 (Live Photo)" : (record.isVideo ? "视频" : "照片"))
                    LabeledContent("大小", value: formatByteCount(record.size))
                    LabeledContent("拍摄时间", value: formatDate(exif.takenAt ?? record.takenAt))
                    if let res = exif.resolutionText {
                        LabeledContent("分辨率", value: res)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("云端路径").font(.caption).foregroundStyle(.secondary)
                        Text(record.remotePath).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }

                if !record.isVideo {
                    Section("拍摄与 EXIF 参数") {
                        if isLoadingExif {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在按需读取 96 KB 头部 EXIF...")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } else if exif.cameraSummary == nil && exif.exposureSummary == nil && exif.lensModel == nil {
                            Text("该文件未包含相机 EXIF 拍摄信息")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            if let cam = exif.cameraSummary { LabeledContent("相机", value: cam) }
                            if let lens = exif.lensModel, !lens.isEmpty { LabeledContent("镜头", value: lens) }
                            if let exp = exif.exposureSummary { LabeledContent("曝光参数", value: exp) }
                        }
                    }

                    if let lat = exif.gpsLatitude, let lon = exif.gpsLongitude {
                        Section("拍摄地点 (GPS)") {
                            LabeledContent("坐标", value: String(format: "%.5f, %.5f", lat, lon))
                            Button {
                                if let url = URL(string: "https://maps.apple.com/?ll=\(lat),\(lon)&q=\(record.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Photo")") {
                                    UIApplication.shared.open(url)
                                }
                            } label: {
                                Label("在 Apple 地图中查看位置", systemImage: "map.fill")
                            }
                        }
                    }
                }

                Section("操作") {
                    Button(action: onDownload) {
                        Label("下载并保存 / 共享原文件", systemImage: "square.and.arrow.down")
                    }
                    Button(action: onCopyLink) {
                        Label("复制当前访问直链", systemImage: "link")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("照片详细信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成", action: onClose)
                }
            }
        }
    }

    private func formatDate(_ date: Date) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "未知" }
        let f = DateFormatter()
        f.dateFormat = "yyyy年MM月dd日 HH:mm:ss"
        return f.string(from: date)
    }
}
