import Foundation
import UIKit

struct Track: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var mime: String
    var size: Int
    var parent: String?
    var modified: String?
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var track = 0
    var disc = 0
    var scanned = false

    var baseName: String {
        let n = (name as NSString).deletingPathExtension
        return n.isEmpty ? name : n
    }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var displayTitle: String { title ?? baseName }
    var displayArtist: String { artist ?? albumArtist ?? "Unknown Artist" }
    var sortArtist: String { albumArtist ?? artist ?? "Unknown Artist" }
    var albumKey: String {
        if let album { return "a:" + ((albumArtist ?? "") + "|" + album).lowercased() }
        return "f:" + (parent ?? "root")
    }
}

struct Folder: Codable, Hashable {
    let id: String
    var name: String
    var parent: String?
}

struct Album: Identifiable, Hashable {
    let id: String // albumKey
    let title: String
    let artist: String
    var tracks: [Track]
}

struct Artist: Identifiable, Hashable {
    var id: String { name }
    let name: String
    var albums: [Album]
    var tracks: [Track] { albums.flatMap(\.tracks) }
}

private struct Snapshot: Codable {
    var tracks: [Track]
    var folders: [Folder]
    var covers: [String: String] // folder id → image file id
    var lastSync: Date?
}

/// The local music library: built from Drive, tags filled in by a background scan.
@MainActor
final class Library: ObservableObject {
    static let shared = Library()

    @Published private(set) var tracks: [Track] = []
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    @Published private(set) var revision = 0

    private(set) var folders: [String: Folder] = [:]
    private var covers: [String: String] = [:]
    private(set) var lastSync: Date?

    // derived
    private(set) var albums: [Album] = []
    private(set) var artists: [Artist] = []
    private(set) var genres: [(String, [Track])] = []
    private(set) var songs: [Track] = []
    private var byID: [String: Track] = [:]

    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("library.json")
    }()

    init() {
        if let d = try? Data(contentsOf: fileURL), let s = try? JSONDecoder().decode(Snapshot.self, from: d) {
            tracks = s.tracks
            folders = Dictionary(uniqueKeysWithValues: s.folders.map { ($0.id, $0) })
            covers = s.covers
            lastSync = s.lastSync
        }
        rebuild()
    }

    func track(_ id: String) -> Track? { byID[id] }

    func folderName(_ id: String?) -> String? { id.flatMap { folders[$0]?.name } }

    private func save() {
        let s = Snapshot(tracks: tracks, folders: Array(folders.values), covers: covers, lastSync: lastSync)
        let url = fileURL
        Task.detached(priority: .background) {
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) }
        }
    }

    struct Derived {
        var albums: [Album] = []
        var artists: [Artist] = []
        var genres: [(String, [Track])] = []
        var songs: [Track] = []
        var byID: [String: Track] = [:]
    }

    /// Pure function: grouping and sorting the whole library. Runs off the main thread.
    nonisolated static func derive(_ tracks: [Track], _ folders: [String: Folder]) -> Derived {
        var d = Derived()
        d.byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let order: (Track, Track) -> Bool = {
            ($0.disc, $0.track, $0.displayTitle.lowercased()) < ($1.disc, $1.track, $1.displayTitle.lowercased())
        }
        var groups: [String: [Track]] = [:]
        for t in tracks { groups[t.albumKey, default: []].append(t) }
        d.albums = groups.map { key, ts in
            let ts = ts.sorted(by: order)
            let first = ts[0]
            let title = first.album ?? first.parent.flatMap { folders[$0]?.name } ?? "Unknown Album"
            let artists = Set(ts.compactMap(\.artist))
            let artist = first.albumArtist ?? (artists.count == 1 ? artists.first! : (artists.isEmpty ? "Unknown Artist" : "Various Artists"))
            return Album(id: key, title: title, artist: artist, tracks: ts)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        var byArtist: [String: [Album]] = [:]
        for a in d.albums { byArtist[a.artist, default: []].append(a) }
        d.artists = byArtist.map { Artist(name: $0.key, albums: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        var byGenre: [String: [Track]] = [:]
        for t in tracks { if let g = t.genre { byGenre[g, default: []].append(t) } }
        d.genres = byGenre.map { ($0.key, $0.value.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }) }
            .sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }

        d.songs = tracks.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        return d
    }

    private func assign(_ d: Derived) {
        albums = d.albums; artists = d.artists; genres = d.genres; songs = d.songs; byID = d.byID
        revision += 1
    }

    /// Synchronous rebuild (launch only).
    private func rebuild() { assign(Self.derive(tracks, folders)) }

    private var rebuildGen = 0
    /// Rebuilds the indexes in the background and swaps them in when done; newer requests win.
    private func rebuildAsync() async {
        rebuildGen += 1
        let gen = rebuildGen, t = tracks, f = folders
        let d = await Task.detached(priority: .utility) { Library.derive(t, f) }.value
        if gen == rebuildGen { assign(d) }
    }

    // MARK: status (throttled so the UI isn't redrawn for every file)

    private var lastStatusAt = Date.distantPast
    private func setStatus(_ s: String, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastStatusAt) > 0.5 else { return }
        lastStatusAt = now
        if status != s { status = s }
    }

    // MARK: folders view

    /// Sub-folders of `id` (nil = top level) that contain audio somewhere below, plus the tracks directly inside.
    func folderContents(_ id: String?) -> (folders: [Folder], tracks: [Track]) {
        var withAudio = Set<String>()
        for t in tracks {
            var p = t.parent, hops = 0
            while let cur = p, hops < 64, !withAudio.contains(cur) { withAudio.insert(cur); p = folders[cur]?.parent; hops += 1 }
        }
        let subs: [Folder]
        if let id {
            subs = folders.values.filter { $0.parent == id && withAudio.contains($0.id) }
        } else {
            // top level: folders with audio whose parent is unknown or has no audio
            subs = folders.values.filter { withAudio.contains($0.id) && ($0.parent == nil || folders[$0.parent!] == nil) }
        }
        let direct = id == nil ? tracks.filter { $0.parent == nil || folders[$0.parent!] == nil } : tracks.filter { $0.parent == id }
        return (subs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                direct.sorted { ($0.track, $0.displayTitle) < ($1.track, $1.displayTitle) })
    }

    // MARK: sync

    // MARK: music folder

    /// The Drive folder the library is built from; nil = all of My Drive.
    var musicFolderID: String? { UserDefaults.standard.string(forKey: "musicFolderID") }
    var musicFolderName: String { UserDefaults.standard.string(forKey: "musicFolderName") ?? "All of My Drive" }
    var musicFolderChosen: Bool { UserDefaults.standard.bool(forKey: "musicFolderChosen") }

    func setMusicFolder(id: String?, name: String?) {
        let d = UserDefaults.standard
        d.set(id, forKey: "musicFolderID"); d.set(name, forKey: "musicFolderName"); d.set(true, forKey: "musicFolderChosen")
        syncTask?.cancel()
        syncTask = nil
        busy = false
        tracks = []; folders = [:]; covers = [:]; lastSync = nil
        rebuildGen += 1
        rebuild(); save()
        sync()
    }

    // MARK: sync

    private var syncTask: Task<Void, Never>?

    func sync() {
        guard !busy, Auth.shared.isSignedIn else { return }
        busy = true
        syncTask = Task {
            do {
                try await runSync()
                await scanTags()
                await fillFolderArt()
                setStatus("", force: true)
            } catch is CancellationError {
                return
            } catch {
                setStatus(error.localizedDescription, force: true)
            }
            if !Task.isCancelled { busy = false }
        }
    }

    /// `(a in parents or b in parents …)` clauses, 40 folders per query.
    private static func parentClauses(_ ids: [String]) -> [String] {
        stride(from: 0, to: ids.count, by: 40).map { i in
            "(" + ids[i..<min(ids.count, i + 40)].map { "'\($0)' in parents" }.joined(separator: " or ") + ")"
        }
    }

    private func runSync() async throws {
        setStatus("Reading folders…", force: true)
        var newFolders: [String: Folder] = [:]
        var scopes: [String] = [""] // extra query clauses; "" = whole Drive
        if let root = musicFolderID {
            // Walk only the chosen folder's subtree, level by level.
            newFolders[root] = Folder(id: root, name: musicFolderName, parent: nil)
            var frontier = [root]
            while !frontier.isEmpty {
                try Task.checkCancellation()
                var next: [String] = []
                for clause in Self.parentClauses(frontier) {
                    try await Drive.listAll(q: "mimeType = '\(Drive.folderMime)' and trashed = false and \(clause)", fields: "id,name,parents") { page in
                        for f in page where newFolders[f.id] == nil {
                            let parent = f.parents?.first { newFolders[$0] != nil } ?? f.parents?.first
                            newFolders[f.id] = Folder(id: f.id, name: f.name, parent: parent)
                            next.append(f.id)
                        }
                        let n = newFolders.count; await MainActor.run { self.setStatus("Reading folders… \(n)") }
                    }
                }
                frontier = next
            }
            scopes = Self.parentClauses(Array(newFolders.keys)).map { " and " + $0 }
        } else {
            try await Drive.listAll(q: "mimeType = '\(Drive.folderMime)' and trashed = false", fields: "id,name,parents") { page in
                for f in page { newFolders[f.id] = Folder(id: f.id, name: f.name, parent: f.parents?.first) }
                let n = newFolders.count; await MainActor.run { self.setStatus("Reading folders… \(n)") }
            }
        }
        setStatus("Finding music…", force: true)
        var found: [Track] = []
        var seen = Set<String>()
        let old = byID
        for scope in scopes {
            try Task.checkCancellation()
            try await Drive.listAll(q: "mimeType contains 'audio/' and trashed = false" + scope,
                                    fields: "id,name,mimeType,size,parents,modifiedTime") { page in
                for f in page where seen.insert(f.id).inserted {
                    let parent = f.parents?.first { newFolders[$0] != nil } ?? f.parents?.first
                    if var t = old[f.id], t.modified == f.modifiedTime {
                        t.name = f.name; t.parent = parent
                        found.append(t)
                    } else {
                        found.append(Track(id: f.id, name: f.name, mime: f.mimeType ?? "", size: Int(f.size ?? "") ?? 0,
                                           parent: parent, modified: f.modifiedTime))
                    }
                }
                let n = found.count; await MainActor.run { self.setStatus("Finding music… \(n)") }
            }
        }
        var newCovers: [String: String] = [:]
        let names = "(name contains 'cover' or name contains 'Cover' or name contains 'folder' or name contains 'Folder' or name contains 'front' or name contains 'Front' or name contains 'album' or name contains 'AlbumArt')"
        for scope in scopes {
            try? await Drive.listAll(q: "mimeType contains 'image/' and trashed = false and \(names)" + scope, fields: "id,name,parents") { page in
                for f in page { if let p = f.parents?.first, newCovers[p] == nil { newCovers[p] = f.id } }
            }
        }
        try Task.checkCancellation()
        folders = newFolders
        tracks = found
        covers = newCovers
        lastSync = Date()
        await rebuildAsync()
        save()
    }

    private func scanTags() async {
        let todo = tracks.filter { !$0.scanned && $0.size > 0 }
        guard !todo.isEmpty else { return }
        var done = 0
        var pending: [String: (Tags?)] = [:]
        var lastApply = Date()
        await withTaskGroup(of: (String, Tags?, Bool).self) { group in
            var next = 0
            let work: @Sendable (Track) async -> (String, Tags?, Bool) = { t in
                do {
                    var tags = try await TagReader.read(size: t.size) { from, to in try await Drive.range(t.id, from: from, to: to) }
                    // decode + resize artwork here, off the main thread
                    if let art = tags?.art {
                        var probe = t
                        probe.album = tags?.album?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        probe.albumArtist = tags?.albumArtist?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        if !ArtStore.shared.has(probe.albumKey) { ArtStore.shared.store(art, for: probe.albumKey) }
                        tags?.art = nil
                    }
                    return (t.id, tags, true)
                } catch {
                    return (t.id, nil, false) // network trouble: try again on the next sync
                }
            }
            while next < min(6, todo.count) { let t = todo[next]; group.addTask(priority: .utility) { await work(t) }; next += 1 }
            while let (id, tags, ok) = await group.next() {
                if ok { pending.updateValue(tags, forKey: id) }
                done += 1
                setStatus("Reading tags… \(done) of \(todo.count)")
                if pending.count >= 300 || (pending.count > 0 && Date().timeIntervalSince(lastApply) > 4) {
                    await apply(pending); pending.removeAll(); lastApply = Date()
                }
                if Task.isCancelled { group.cancelAll(); break }
                if next < todo.count { let t = todo[next]; group.addTask(priority: .utility) { await work(t) }; next += 1 }
            }
        }
        if Task.isCancelled { return }
        await apply(pending)
        save()
    }

    private func apply(_ results: [String: Tags?]) async {
        guard !results.isEmpty else { return }
        func n(_ s: String?) -> String? { s?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        for i in tracks.indices {
            guard let r = results[tracks[i].id] else { continue }
            tracks[i].scanned = true
            if let tags = r {
                tracks[i].title = n(tags.title); tracks[i].artist = n(tags.artist); tracks[i].album = n(tags.album)
                tracks[i].albumArtist = n(tags.albumArtist); tracks[i].genre = n(tags.genre)
                tracks[i].track = tags.track; tracks[i].disc = tags.disc
            }
        }
        await rebuildAsync()
    }

    private func fillFolderArt() async {
        for album in albums where !ArtStore.shared.has(album.id) {
            if Task.isCancelled { return }
            guard let parent = album.tracks.first?.parent, let img = covers[parent] else { continue }
            if let data = try? await Drive.get(Drive.mediaURL(img)) {
                let key = album.id
                await Task.detached(priority: .utility) { ArtStore.shared.store(data, for: key) }.value
                revision += 1
            }
        }
    }

    func reset() {
        tracks = []; folders = [:]; covers = [:]; lastSync = nil
        ArtStore.shared.clear()
        rebuild(); save()
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
