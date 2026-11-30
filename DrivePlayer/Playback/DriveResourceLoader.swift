import AVFoundation
import UniformTypeIdentifiers

/// Streams a Drive file into AVPlayer.
///
/// AVPlayer can't reliably play `files/{id}?alt=media` directly: the URL has no file extension and the
/// request needs an Authorization header, which often ends in "The operation could not be completed".
/// Here AVPlayer asks for a custom `driveplayer://` URL; we answer with the file's type and size, and serve
/// every byte range it requests with our own authorised Range requests to Drive.
final class DriveResourceLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate {
    static let shared = DriveResourceLoader()
    static let scheme = "driveplayer"

    private let queue = DispatchQueue(label: "app.oursblanc.driveplayer.loader")
    private lazy var session: URLSession = {
        let q = OperationQueue()
        q.underlyingQueue = queue
        q.maxConcurrentOperationCount = 1
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        return URLSession(configuration: cfg, delegate: self, delegateQueue: q)
    }()

    // all touched only on `queue`
    private var byTask: [Int: AVAssetResourceLoadingRequest] = [:]
    private var pendingCancel = Set<ObjectIdentifier>()

    func asset(for t: Track) -> AVURLAsset {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = "file"
        c.path = "/" + t.id
        c.queryItems = [.init(name: "size", value: "\(t.size)"), .init(name: "type", value: Self.uti(for: t))]
        let asset = AVURLAsset(url: c.url!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    static func uti(for t: Track) -> String {
        if !t.ext.isEmpty, let u = UTType(filenameExtension: t.ext), u.conforms(to: .audio) { return u.identifier }
        if let u = UTType(mimeType: t.mime), u.conforms(to: .audio) { return u.identifier }
        switch t.mime {
        case "audio/x-m4a", "audio/mp4", "audio/m4a": return "com.apple.m4a-audio"
        case "audio/flac", "audio/x-flac": return "org.xiph.flac"
        case "audio/wav", "audio/x-wav": return "com.microsoft.waveform-audio"
        default: return "public.mp3"
        }
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource req: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = req.request.url, url.scheme == Self.scheme,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let id = String(c.path.dropFirst())
        let size = Int64(c.queryItems?.first { $0.name == "size" }?.value ?? "") ?? 0
        let type = c.queryItems?.first { $0.name == "type" }?.value ?? "public.mp3"

        if let info = req.contentInformationRequest {
            info.contentType = type
            info.contentLength = size
            info.isByteRangeAccessSupported = true
        }
        guard let data = req.dataRequest else { req.finishLoading(); return true }

        let start = data.currentOffset != 0 ? data.currentOffset : data.requestedOffset
        var end: Int64 = data.requestsAllDataToEndOfResource || data.requestedLength <= 0
            ? size - 1 : start + Int64(data.requestedLength) - 1
        if size > 0 { end = min(end, size - 1) }
        guard size == 0 || start <= end else { req.finishLoading(); return true }

        Task {
            do {
                let token = try await Auth.shared.token()
                var r = URLRequest(url: Drive.mediaURL(id))
                r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                r.setValue(size > 0 ? "bytes=\(start)-\(end)" : "bytes=\(start)-", forHTTPHeaderField: "Range")
                queue.async {
                    if self.pendingCancel.remove(ObjectIdentifier(req)) != nil { return }
                    let task = self.session.dataTask(with: r)
                    self.byTask[task.taskIdentifier] = req
                    task.resume()
                }
            } catch {
                queue.async { if !req.isFinished && !req.isCancelled { req.finishLoading(with: error) } }
            }
        }
        return true
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel req: AVAssetResourceLoadingRequest) {
        if let (id, _) = byTask.first(where: { $0.value === req }) {
            byTask[id] = nil
            session.getAllTasks { tasks in tasks.first { $0.taskIdentifier == id }?.cancel() }
        } else {
            pendingCancel.insert(ObjectIdentifier(req)) // token still being fetched
        }
    }

    // MARK: URLSessionDataDelegate (runs on `queue`)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 || code == 206 else {
            if code == 401 { Task { await Auth.shared.invalidate() } }
            if let req = byTask.removeValue(forKey: dataTask.taskIdentifier), !req.isFinished {
                req.finishLoading(with: NSError(domain: "Drive", code: code,
                                                userInfo: [NSLocalizedDescriptionKey: "Drive returned \(code)"]))
            }
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let req = byTask[dataTask.taskIdentifier], !req.isCancelled else { return }
        req.dataRequest?.respond(with: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let req = byTask.removeValue(forKey: task.taskIdentifier), !req.isFinished, !req.isCancelled else { return }
        if let error, (error as NSError).code != NSURLErrorCancelled { req.finishLoading(with: error) }
        else { req.finishLoading() }
    }
}
