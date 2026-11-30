import Foundation

/// Saves tracks to the phone for offline playback (Documents/Music), one or two at a time.
@MainActor
final class Downloads: ObservableObject {
    static let shared = Downloads()

    @Published private(set) var saved: Set<String> = []
    @Published private(set) var queue: [String] = []
    @Published private(set) var active: [String: Double] = [:] // id → 0…1

    private let dir: URL
    private let indexURL: URL
    private let session: URLSession
    private let maxParallel = 2

    init() {
        // Downloads live in Application Support; Documents is left for the user's own music (visible in Files).
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = support.appendingPathComponent("Downloads")
        indexURL = support.appendingPathComponent("downloads.json")
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        let oldDir = docs.appendingPathComponent("Music"), oldIndex = docs.appendingPathComponent("downloads.json")
        if fm.fileExists(atPath: oldIndex.path), !fm.fileExists(atPath: dir.path) { // migrate from 0.1.0
            try? fm.moveItem(at: oldDir, to: dir)
            try? fm.moveItem(at: oldIndex, to: indexURL)
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: docs.appendingPathComponent("Music"), withIntermediateDirectories: true)
        var u = dir; var rv = URLResourceValues(); rv.isExcludedFromBackup = true; try? u.setResourceValues(rv)
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        session = URLSession(configuration: cfg)
        if let d = try? Data(contentsOf: indexURL), let s = try? JSONDecoder().decode(Set<String>.self, from: d) {
            saved = s.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
                .reduce(into: Set<String>()) { $0.insert($1) }
        }
        // stored as "<id>.<ext>" file names; keep ids in `saved`
        saved = Set(saved.map { ($0 as NSString).deletingPathExtension })
    }

    func fileName(_ t: Track) -> String { t.id + "." + (t.ext.isEmpty ? "mp3" : t.ext) }
    func localURL(_ t: Track) -> URL? {
        guard saved.contains(t.id) else { return nil }
        let u = dir.appendingPathComponent(fileName(t))
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    enum State { case none, queued, downloading(Double), saved }
    func state(_ id: String) -> State {
        if saved.contains(id) { return .saved }
        if let p = active[id] { return .downloading(p) }
        if queue.contains(id) { return .queued }
        return .none
    }

    var pendingCount: Int { queue.count + active.count }

    func enqueue(_ tracks: [Track]) {
        for t in tracks where !saved.contains(t.id) && !queue.contains(t.id) && active[t.id] == nil { queue.append(t.id) }
        pump()
    }

    func remove(_ tracks: [Track]) {
        for t in tracks {
            queue.removeAll { $0 == t.id }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(fileName(t)))
            saved.remove(t.id)
        }
        persist()
    }

    func cancelAll() { queue.removeAll() }

    private func persist() {
        let names = saved.compactMap { id in Library.shared.track(id).map(fileName) }
        if let d = try? JSONEncoder().encode(Set(names)) { try? d.write(to: indexURL, options: .atomic) }
    }

    private func pump() {
        while active.count < maxParallel, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let t = Library.shared.track(id) else { continue }
            active[id] = 0
            Task { await run(t) }
        }
    }

    private func run(_ t: Track) async {
        defer { active[t.id] = nil; pump() }
        guard let token = try? await Auth.shared.token() else { return }
        var r = URLRequest(url: Drive.mediaURL(t.id))
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let dest = dir.appendingPathComponent(fileName(t))
        let id = t.id
        let ok: Bool = await withCheckedContinuation { cont in
            var observation: NSKeyValueObservation?
            let task = session.downloadTask(with: r) { url, resp, _ in
                observation?.invalidate()
                guard let url, (resp as? HTTPURLResponse)?.statusCode == 200 else { cont.resume(returning: false); return }
                // the temp file must be moved before this handler returns
                try? FileManager.default.removeItem(at: dest)
                cont.resume(returning: (try? FileManager.default.moveItem(at: url, to: dest)) != nil)
            }
            var last = 0.0
            observation = task.progress.observe(\.fractionCompleted) { p, _ in
                let f = p.fractionCompleted
                guard f - last >= 0.02 else { return }
                last = f
                Task { @MainActor in if self.active[id] != nil { self.active[id] = f } }
            }
            task.priority = URLSessionTask.lowPriority
            task.resume()
        }
        if ok { saved.insert(t.id); persist() }
    }
}
