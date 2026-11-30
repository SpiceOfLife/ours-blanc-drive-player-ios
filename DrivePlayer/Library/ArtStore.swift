import UIKit
import CryptoKit

/// Album artwork on disk (one JPEG per album key) with an in-memory cache.
final class ArtStore {
    static let shared = ArtStore()

    private let dir: URL
    private let cache = NSCache<NSString, UIImage>()
    private var known = Set<String>()
    private let lock = NSLock()

    init() {
        dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("art")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        known = Set(names.map { ($0 as NSString).deletingPathExtension })
        cache.countLimit = 200
    }

    private func file(_ key: String) -> (String, URL) {
        let h = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return (h, dir.appendingPathComponent(h + ".jpg"))
    }

    func has(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return known.contains(file(key).0)
    }

    func store(_ data: Data, for key: String) {
        guard let img = UIImage(data: data) else { return }
        let side: CGFloat = 600
        let scale = min(1, side / max(img.size.width, img.size.height))
        let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        let (h, url) = file(key)
        guard let jpg = small.jpegData(compressionQuality: 0.85) else { return }
        try? jpg.write(to: url, options: .atomic)
        lock.lock(); known.insert(h); lock.unlock()
        cache.setObject(small, forKey: h as NSString)
    }

    /// Memory cache only — safe to call while drawing.
    func cached(_ key: String) -> UIImage? { cache.object(forKey: file(key).0 as NSString) }

    func image(_ key: String) -> UIImage? {
        let (h, url) = file(key)
        if let i = cache.object(forKey: h as NSString) { return i }
        guard has(key), let i = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(i, forKey: h as NSString)
        return i
    }

    func clear() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lock.lock(); known.removeAll(); lock.unlock()
        cache.removeAllObjects()
    }
}
