import SwiftUI
import AVKit
import ImageIO

enum MediaKind { case photo, video, audio, folder, other }

extension Entry {
    var kind:MediaKind {
        if is_dir { return .folder }
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg","jpeg","png","bmp","webp","avif","gif","heic","heif","tif","tiff","jxl": return .photo
        case "mp4","mov","m4v","mkv","avi","ts","webm","m3u8","mpg","mpeg","flv","mts","m2ts","3gp": return .video
        case "aac","flac","mp3","m4a","wav","aiff","alac","ogg": return .audio
        default: return .other
        }
    }
    var kindLabel:String {
        switch kind {
        case .folder:return "文件夹"
        case .photo:return "图片"
        case .video:return "视频"
        case .audio:return "音频"
        case .other:return "文件"
        }
    }
    var displaySize:String {
        if size < 0 || (is_dir && size == 0) { return "未提供" }
        return ByteCountFormatter.string(fromByteCount:size,countStyle:.file)
    }
}

struct Inspection:Identifiable {
    let id = UUID()
    let entry:Entry
    let path:String
    let preview:Bool
}

extension API {
    // The local OpenList 4.2.10 proxy resolves provider credentials and byte ranges.
    func stream(_ path:String, info:Entry) throws -> URL {
        guard path.hasPrefix("/"), !info.is_dir,site.endpoint.host == "127.0.0.1",
              var parts = URLComponents(url:site.endpoint,resolvingAgainstBaseURL:false) else { throw Failure.invalid }
        parts.path = "/p"+path
        var query = [URLQueryItem(name:"force",value:"1"),URLQueryItem(name:"d",value:"1")]
        if let sign = info.sign,!sign.isEmpty { query.append(URLQueryItem(name:"sign",value:sign)) }
        parts.queryItems = query
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B")
        guard let url = parts.url else { throw Failure.invalid }
        return url
    }
}

enum MediaRead {
    static func photo(_ url:URL, pixels:Int, maxBytes:Int) async throws -> CGImage {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        let session = URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let (bytes,res) = try await session.bytes(from:url)
        guard (res as? HTTPURLResponse)?.statusCode == 200,res.expectedContentLength <= Int64(maxBytes) else { throw Failure.unsupported }
        var data = Data()
        for try await byte in bytes {
            if data.count >= maxBytes { throw Failure.unsupported }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:pixels,
                kCGImageSourceShouldCacheImmediately:true
              ] as CFDictionary) else { throw Failure.unsupported }
        return image
    }
    static func frame(_ url:URL) async throws -> CGImage {
        let asset = AVURLAsset(url:url)
        let gen = AVAssetImageGenerator(asset:asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width:480,height:320)
        return try await withTaskCancellationHandler {
            defer { asset.cancelLoading() }
            do { return try await gen.image(at:CMTime(seconds:1,preferredTimescale:600)).image }
            catch { try Task.checkCancellation(); return try await gen.image(at:.zero).image }
        } onCancel:{ gen.cancelAllCGImageGeneration(); asset.cancelLoading() }
    }
    static func cover(api:API,path:String,entry:Entry) async throws -> CGImage {
        try Task.checkCancellation()
        if let thumb = entry.thumb, !thumb.isEmpty,
           let url = URL(string:thumb,relativeTo:api.site.endpoint)?.absoluteURL,
           url.user == nil, url.password == nil,
           url.scheme == "https" || (url.host == "127.0.0.1" && url.port == api.site.endpoint.port && url.scheme == "http"),
           let img = try? await photo(url,pixels:480,maxBytes:4*1024*1024) { return img }
        try Task.checkCancellation()
        switch entry.kind {
        case .folder:
            let children = try await api.firstPage(path).0
            let photos = children.filter { $0.kind == .photo }
            let posters = photos.filter { ["poster","cover","folder","fanart"].contains(($0.name as NSString).deletingPathExtension.lowercased()) }
            let videos = children.filter { $0.kind == .video }
            for item in Array(posters.prefix(1)) + Array(videos.prefix(1)) + Array(photos.prefix(1)) {
                try Task.checkCancellation()
                if let image = try? await cover(api:api,path:child(path,item.name),entry:item) { return image }
            }
            throw Failure.unsupported
        case .video,.photo:
            if entry.kind == .photo && entry.size > 16*1024*1024 { throw Failure.unsupported }
            let url = try api.stream(path,info:entry)
            if entry.kind == .video { return try await frame(url) }
            return try await photo(url,pixels:480,maxBytes:16*1024*1024)
        default:throw Failure.unsupported
        }
    }
}

@MainActor final class CoverCache {
    private let images = NSCache<NSString,NSImage>()
    private var active = 0
    var version = UUID()
    init() { images.totalCostLimit = 64*1024*1024; images.countLimit = 256 }
    func reset() { images.removeAllObjects(); version = UUID() }
    func load(api:API,path:String,entry:Entry) async -> NSImage? {
        guard entry.kind != .other || !(entry.thumb ?? "").isEmpty else { return nil }
        let key = (path+"\0"+entry.modified+"\0"+String(entry.size)) as NSString
        if let hit = images.object(forKey:key) { return hit }
        let generation = version
        while active >= 4 && !Task.isCancelled { try? await Task.sleep(nanoseconds:90_000_000) }
        guard !Task.isCancelled, generation == version else { return nil }
        active += 1
        defer { active -= 1 }
        guard let cg = try? await MediaRead.cover(api:api,path:path,entry:entry),
              !Task.isCancelled, generation == version else { return nil }
        let img = NSImage(cgImage:cg,size:.zero)
        images.setObject(img,forKey:key,cost:cg.bytesPerRow*cg.height)
        return img
    }
}

@MainActor final class CoverState:ObservableObject { @Published var image:NSImage? }
struct CoverView:View {
    let admin:NativeAdmin
    let item:Entry
    let path:String
    let large:Bool
    let symbol:String
    @StateObject private var state = CoverState()
    var body:some View {
        let w:CGFloat = large ? 138:58
        let h:CGFloat = large ? 86:40
        ZStack {
            if let image = state.image {
                Image(nsImage:image).resizable().scaledToFill().frame(width:w,height:h).clipped()
                    .clipShape(RoundedRectangle(cornerRadius:large ? 9:5))
                    .overlay(alignment:.bottomTrailing) {
                        if item.is_dir || item.kind == .video {
                            Image(systemName:item.is_dir ? "folder.fill":"play.fill")
                                .font(.system(size:large ? 11:8)).foregroundStyle(.white).padding(4)
                                .background(.black.opacity(0.65),in:RoundedRectangle(cornerRadius:4)).padding(3)
                        }
                    }
            } else {
                Image(systemName:symbol).font(.system(size:large ? 37:21))
                    .foregroundStyle(item.is_dir ? Color.accentColor : Color.secondary)
            }
        }.frame(width:w,height:h)
        .task(id:path+"|"+item.modified+admin.covers.version.uuidString) {
            state.image = nil
            guard let api = try? admin.filesAPI() else { return }
            try? await Task.sleep(nanoseconds:150_000_000)
            guard !Task.isCancelled else { return }
            let img = await admin.covers.load(api:api,path:path,entry:item)
            if !Task.isCancelled { state.image = img }
        }
    }
}

@MainActor final class InspectorModel:ObservableObject {
    @Published var photo:NSImage?
    @Published var player:AVPlayer?
    @Published var error = ""
    @Published var extra:Entry?
    @Published var count:Int?
    @Published var details = false
    @Published var ready = false
    private var observation:NSKeyValueObservation?
    func stop() { observation = nil; player?.pause(); player?.replaceCurrentItem(with:nil); player = nil }
    func start(_ inspection:Inspection,admin:NativeAdmin) async {
        let entry = inspection.entry
        let path = inspection.path
        do {
            let api = try admin.filesAPI()
            if entry.is_dir {
                count = try? await api.firstPage(path,limit:1).1
                photo = await admin.covers.load(api:api,path:path,entry:entry)
            }
            let info = try await api.get(path)
            try Task.checkCancellation()
            extra = info
            guard inspection.preview,!entry.is_dir else { return }
            let url = try api.stream(path,info:info)
            if entry.kind == .photo {
                let cg = try await MediaRead.photo(url,pixels:4096,maxBytes:64*1024*1024)
                photo = NSImage(cgImage:cg,size:.zero)
            } else if entry.kind == .video || entry.kind == .audio {
                let item = AVPlayerItem(url:url)
                item.preferredForwardBufferDuration = 8
                let p = AVPlayer(playerItem:item)
                player = p
                observation = item.observe(\.status,options:[.initial,.new]) { [weak self] item,_ in
                    Task { @MainActor in
                        guard let self, self.player?.currentItem === item else { return }
                        if item.status == .readyToPlay { self.ready = true }
                        if item.status == .failed { self.error = "无法在线播放。请检查连接、驱动权限或媒体编码。" }
                    }
                }
                p.play()
            }
        } catch {
            if !Task.isCancelled { self.error = inspection.preview ? "无法加载预览，请检查文件格式或访问权限。" : "部分详细信息暂不可用。" }
        }
    }
}

struct InspectorPane:View {
    let admin:NativeAdmin
    let selection:Inspection
    @StateObject private var model = InspectorModel()
    @Environment(\.dismiss) var dismiss
    var body:some View {
        let entry = selection.entry
        let preview = selection.preview
        VStack(spacing:0) {
            HStack(spacing:14) {
                Text(entry.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if preview { Button(model.details ? "返回预览":"详细信息") { model.details.toggle() } }
                if !entry.is_dir {
                    Button("下载到…") { if admin.saveFile(entry,path:selection.path) { dismiss() } }
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            if !preview || model.details {
                info
            } else if let player = model.player, model.error.isEmpty {
                VideoPlayer(player:player).overlay { if !model.ready { ProgressView().tint(.white) } }
            } else if let photo = model.photo {
                Image(nsImage:photo).resizable().scaledToFit().frame(maxWidth:.infinity,maxHeight:.infinity).background(Color.black)
            } else if model.error.isEmpty {
                ProgressView().frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            if !model.error.isEmpty {
                Label(model.error,systemImage:"exclamationmark.triangle").padding(16).frame(maxWidth:.infinity,maxHeight:preview ? .infinity:nil)
            }
        }.frame(width:preview ? 840:560,height:preview ? 510:465)
            .task { await model.start(selection,admin:admin) }
            .onDisappear { model.stop() }
    }
    func date(_ raw:String?) -> String {
        guard let raw,!raw.hasPrefix("0001") else { return "未提供" }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        return (format.date(from:raw) ?? ISO8601DateFormatter().date(from:raw))?.formatted(date:.abbreviated,time:.standard) ?? raw
    }
    var info:some View {
        let item = model.extra ?? selection.entry
        return Form {
            if item.is_dir, let img = model.photo { Image(nsImage:img).resizable().scaledToFit().frame(height:94) }
            Section("属性") {
                LabeledContent("名称",value:item.name)
                LabeledContent("类型",value:item.kindLabel+(item.is_dir ? "" : "  "+(item.name as NSString).pathExtension.uppercased()))
                LabeledContent("路径",value:selection.path)
                LabeledContent("大小",value:item.displaySize)
                if item.is_dir { LabeledContent("直接子项",value:model.count.map{String($0)+" 项"} ?? "未提供") }
                LabeledContent("修改时间",value:date(item.modified))
                LabeledContent("创建时间",value:date(item.created))
                if let provider = item.provider,!provider.isEmpty { LabeledContent("存储驱动",value:provider) }
                if let hash = item.sha { LabeledContent("SHA-256",value:hash) }
            }
        }.formStyle(.grouped).textSelection(.enabled)
    }
}

private final class DownloadMonitor:NSObject,URLSessionDownloadDelegate,@unchecked Sendable {
    let update:@Sendable (Int64)->Void
    private var last:Int64 = 0
    init(_ update:@escaping @Sendable (Int64)->Void) { self.update = update }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didWriteData bytesWritten:Int64,totalBytesWritten:Int64,totalBytesExpectedToWrite:Int64) {
        if totalBytesWritten-last >= 262144 || totalBytesWritten == totalBytesExpectedToWrite {
            last = totalBytesWritten
            update(totalBytesWritten)
        }
    }
    func urlSession(_ session:URLSession,downloadTask:URLSessionDownloadTask,didFinishDownloadingTo location:URL) {}
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) { completionHandler(nil) }
}

extension API {
    func saveMedia(path:String,to target:URL,progress:@escaping @Sendable (Int64)->Void) async throws {
        let info = try await get(path)
        let url = try stream(path,info:info)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        let (temp,response) = try await session.download(for:URLRequest(url:url),delegate:DownloadMonitor(progress))
        defer { try? FileManager.default.removeItem(at:temp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.unsupported }
        let length = try temp.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? -1
        guard length >= 0,info.size < 0 || Int64(length) == info.size else { throw Failure.inconsistent }
        if let expected = info.sha,!expected.isEmpty,try digest(temp).lowercased() != expected.lowercased() { throw Failure.inconsistent }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at:temp,to:target)
    }
}

extension NativeAdmin {
    func inspectItem(_ item:Entry, preview:Bool) {
        guard let path = try? child(folder,item.name) else { return }
        inspect = Inspection(entry:item,path:path,preview:preview && [.video,.photo,.audio].contains(item.kind))
    }
    @discardableResult func saveFile(_ item:Entry,path:String) -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        guard panel.runModal() == .OK,let url = panel.url else { return false }
        guard !FileManager.default.fileExists(atPath:url.path) else {
            problem = "目标文件已存在，请选择新的文件名。"
            return false
        }
        beginDownload(item,path:path,to:url)
        return true
    }
    func beginDownload(_ item:Entry,path:String,to url:URL) {
        var event = TransferEvent(name:item.name,upload:false)
        event.total = item.size
        event.target = url
        let id = event.id
        transfers.insert(event,at:0)
        trimTransfers()
        notice = "已开始下载，可在「传输任务」查看进度"
        problem = ""
        downloads[id] = Task { [self] in
            defer { downloads[id] = nil }
            let result:String
            do {
                try await filesAPI().saveMedia(path:path,to:url) { [weak self] bytes in
                    Task { @MainActor in
                        guard let self,let i = self.transfers.firstIndex(where:{$0.id == id}),self.downloads[id] != nil else { return }
                        self.transfers[i].bytes = bytes
                    }
                }
                result = "已完成"
            } catch {
                result = Task.isCancelled ? "已取消" : "下载失败"
            }
            if let i = transfers.firstIndex(where:{$0.id == id}) {
                transfers[i].state = result
                if result == "已完成" { transfers[i].bytes = max(0,transfers[i].total) }
                notice = item.name+" · "+result
            }
        }
    }
    func trimTransfers() {
        while transfers.count > 100,let index = transfers.lastIndex(where:{$0.state != "传输中"}) {
            transfers.remove(at:index)
        }
    }
}

struct TransferLine:View {
    @ObservedObject var admin:NativeAdmin
    let event:TransferEvent
    var body:some View {
        HStack(spacing:14) {
            Image(systemName:event.upload ? "arrow.up.circle.fill":"arrow.down.circle.fill").font(.title2).foregroundStyle(.blue)
            VStack(alignment:.leading,spacing:6) {
                Text(event.name).lineLimit(1).truncationMode(.middle)
                if event.state == "传输中" {
                    if !event.upload && event.total > 0 {
                        ProgressView(value:min(1,Double(event.bytes)/Double(event.total)))
                    } else { ProgressView().progressViewStyle(.linear) }
                }
                HStack {
                    Text(event.date,style:.time)
                    if !event.upload {
                        Text(ByteCountFormatter.string(fromByteCount:event.bytes,countStyle:.file))
                        if event.total > 0 { Text("/ "+ByteCountFormatter.string(fromByteCount:event.total,countStyle:.file)) }
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(event.state)
            if let task = admin.downloads[event.id] {
                Button("取消") { task.cancel() }
            } else if let url = event.target,event.state == "已完成" {
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }.padding(.vertical,8)
    }
}

#if SMOKE
enum MediaProbe {
    static func createMovie(_ url:URL) async throws {
        let writer = try AVAssetWriter(outputURL:url,fileType:.mp4)
        let input = AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:320,AVVideoHeightKey:180])
        let buffers = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String:320,kCVPixelBufferHeightKey as String:180])
        writer.add(input)
        guard writer.startWriting() else { throw Failure.unsupported }
        writer.startSession(atSourceTime:.zero)
        guard let pool = buffers.pixelBufferPool else { throw Failure.invalid }
        for idx in 0..<60 {
            for _ in 0..<500 where !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds:5_000_000) }
            var buffer:CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer)
            guard let pixel = buffer else { throw Failure.invalid }
            CVPixelBufferLockBaseAddress(pixel,[])
            memset(CVPixelBufferGetBaseAddress(pixel),Int32(idx*3),CVPixelBufferGetBytesPerRow(pixel)*180)
            CVPixelBufferUnlockBaseAddress(pixel,[])
            guard buffers.append(pixel,withPresentationTime:CMTime(value:Int64(idx),timescale:24)) else { throw Failure.invalid }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure.invalid }
    }
    @MainActor static func test(_ admin:NativeAdmin,root:URL) async throws {
        let directory = root.appendingPathComponent("二级目录")
        let movie = directory.appendingPathComponent("测试 #1.mp4")
        try await createMovie(movie)
        let image = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:120,pixelsHigh:60,bitsPerSample:8,samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        memset(image.bitmapData,130,image.bytesPerRow*60)
        try image.representation(using:.png,properties:[:])!.write(to:root.appendingPathComponent("图片.png"))
        try await admin.browse("/test",fresh:true)
        let api = try admin.filesAPI()
        guard let pic = admin.files.first(where:{$0.kind == .photo}),let dir = admin.files.first(where:{$0.is_dir}) else { throw Failure.invalid }
        let cg = try await MediaRead.cover(api:api,path:"/test/图片.png",entry:pic)
        guard cg.width == 120 else { throw Failure.inconsistent }
        admin.activate(pic)
        guard admin.inspect?.preview == true,admin.transfers.isEmpty else { throw Failure.inconsistent }
        print("PASS photo thumbnail and preview action")
        admin.inspectItem(dir,preview:false)
        let details = InspectorModel()
        try await admin.browse("/test/二级目录",fresh:true)
        await details.start(admin.inspect!,admin:admin)
        guard details.count == 1,details.photo != nil else { throw AdminIssue("folder cover or count") }
        print("PASS folder video cover and item count")
        guard let video = admin.files.first(where:{$0.kind == .video}) else { throw Failure.inconsistent }
        admin.activate(video)
        guard let inspection = admin.inspect,inspection.preview,admin.transfers.isEmpty else { throw Failure.inconsistent }
        let model = InspectorModel()
        await model.start(inspection,admin:admin)
        for _ in 0..<150 {
            if model.ready && (model.player?.currentTime().seconds ?? 0) > 0.05 { break }
            if !model.error.isEmpty { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        guard model.ready,(model.player?.currentTime().seconds ?? 0) > 0.05 else { throw AdminIssue("video playback") }
        model.stop()
        print("PASS AVPlayer streaming and playback clock")
        let output = root.deletingLastPathComponent().appendingPathComponent("received.mp4")
        admin.beginDownload(video,path:inspection.path,to:output)
        for _ in 0..<150 where !admin.downloads.isEmpty { try await Task.sleep(nanoseconds:100_000_000) }
        guard admin.transfers.first?.state == "已完成",try digest(movie) == digest(output) else { throw Failure.inconsistent }
        admin.inspect = nil
        print("PASS explicit download and SHA256 comparison")
    }
}
#endif
