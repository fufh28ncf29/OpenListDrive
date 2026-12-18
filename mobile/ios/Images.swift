import UIKit
import ImageIO

// Reject oversized HTTP 200 responses before collecting data. Also limit chunked responses.
private final class Read: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let limit: Int
    private var data = Data()
    private var completion: CheckedContinuation<Data,Error>?
    private var task: URLSessionDataTask?
    private let lock = NSLock()
    private var cancelled = false
    init(limit: Int) { self.limit = limit }
    private func cancel() {
        lock.lock()
        cancelled = true
        task?.cancel()
        lock.unlock()
    }
    func fetch(_ url: URL, prefix: Bool) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                lock.lock()
                defer { lock.unlock() }
                if cancelled { c.resume(throwing:CancellationError()); return }
                completion = c
                let config = URLSessionConfiguration.ephemeral
                config.urlCache = nil
                config.timeoutIntervalForResource = prefix ? 15 : 90
                let session = URLSession(configuration:config,delegate:self,delegateQueue:nil)
                var request = URLRequest(url:url)
                if prefix { request.setValue("bytes=0-\(limit-1)",forHTTPHeaderField:"Range") }
                task = session.dataTask(with:request)
                task?.resume()
                session.finishTasksAndInvalidate()
            }
        } onCancel: { self.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let r = response as? HTTPURLResponse, [200,206].contains(r.statusCode),
              r.expectedContentLength <= Int64(limit),
              r.statusCode != 206 || r.value(forHTTPHeaderField:"Content-Range")?.lowercased().hasPrefix("bytes 0-") == true
        else { completionHandler(.cancel); return }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        if chunk.count > limit - data.count { dataTask.cancel() } else { data.append(chunk) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { completion?.resume(throwing:error) }
        else { completion?.resume(returning:data) }
        completion = nil
    }
}

actor Images {
    static let shared = Images()
    private let cache = NSCache<NSString, UIImage>()
    private var active = 0
    init() { cache.totalCostLimit = 32*1024*1024; cache.countLimit = 160 }
    func clear() { cache.removeAllObjects() }
    func load(_ item: Entry, base: URL, large: Bool, allowFull: Bool) async throws -> UIImage {
        if !large, let image = cache.object(forKey:item.key as NSString) { return image }
        while active >= 2 { try await Task.sleep(nanoseconds:50_000_000) }
        active += 1
        defer { active -= 1 }
        let limit = large ? 48*1024*1024 : 96*1024
        try Task.checkCancellation()
        if !large, let url = item.thumbnail(base),
           let data = try? await Read(limit:96*1024).fetch(url,prefix:false),
           let image = decode(data,large:false,whole:true) {
            cache.setObject(image,forKey:item.key as NSString,cost:Int(image.size.width*image.size.height)*4)
            return image
        }
        guard item.photo else { throw DriveError("无视频缩略图") }
        try Task.checkCancellation()
        let url = item.proxy(base)
        let data = try? await Read(limit:limit).fetch(url,prefix:!large)
        try Task.checkCancellation()
        var image = data.flatMap { decode($0,large:large,whole:large || Int64($0.count) == item.size) }
        if !large, image == nil, allowFull, item.size > limit, item.size <= 8*1024*1024 {
            let body = try await Read(limit:8*1024*1024).fetch(url,prefix:false)
            image = decode(body,large:false,whole:true)
        }
        try Task.checkCancellation()
        guard let image else { throw DriveError("无法解码，或图片超过读取上限") }
        if !large { cache.setObject(image,forKey:item.key as NSString,cost:Int(image.size.width*image.size.height)*4) }
        return image
    }
    private func decode(_ data: Data, large: Bool, whole: Bool) -> UIImage? {
        let options: [CFString:Any] = [
            kCGImageSourceShouldCache:false, kCGImageSourceCreateThumbnailWithTransform:true,
            kCGImageSourceCreateThumbnailFromImageAlways:large,
            kCGImageSourceCreateThumbnailFromImageIfAbsent:whole,
            kCGImageSourceThumbnailMaxPixelSize:large ? 2800 : 320
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src,0,options as CFDictionary) else { return nil }
        return UIImage(cgImage:image)
    }
}
