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

    private func rebuild() {
        byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let order: (Track, Track) -> Bool = {
            ($0.disc, $0.track, $0.displayTitle.lowercased()) < ($1.disc, $1.track, $1.displayTitle.lowercased())
        }
        var groups: [String: [Track]] = [:]
        for t in tracks { groups[t.albumKey, default: []].append(t) }
        albums = groups.map { key, ts in
            let ts = ts.sorted(by: order)
            let first = ts[0]
            let title = first.album ?? folderName(first.parent) ?? "Unknown Album"
            let artist = first.albumArtist ?? (Set(ts.compactMap(\.artist)).count == 1 ? first.artist! : (ts.contains { $0.artist != nil } ? "Various Artists" : "Unknown Artist"))
            return Album(id: key, title: title, artist: artist, tracks: ts)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        var byArtist: [String: [Album]] = [:]
        for a in albums { byArtist[a.artist, default: []].append(a) }
        artists = byArtist.map { Artist(name: $0.key, albums: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        var byGenre: [String: [Track]] = [:]
        for t in tracks { if let g = t.genre { byGenre[g, default: []].append(t) } }
        genres = byGenre.map { ($0.key, $0.value.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }) }
            .sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }

        songs = tracks.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        revision += 1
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

    func sync() {
        guard !busy, Auth.shared.isSignedIn else { return }
        busy = true
        Task {
            do {
                try await runSync()
                await scanTags()
                await fillFolderArt()
                status = ""
            } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }

    private func runSync() async throws {
        status = "Reading folders…"
        var newFolders: [String: Folder] = [:]
        try await Drive.listAll(q: "mimeType = '\(Drive.folderMime)' and trashed = false", fields: "id,name,parents") { page in
            for f in page { newFolders[f.id] = Folder(id: f.id, name: f.name, parent: f.parents?.first) }
            await MainActor.run { self.status = "Reading folders… \(newFolders.count)" }
        }
        status = "Finding music…"
        var found: [Track] = []
        let old = byID
        try await Drive.listAll(q: "mimeType contains 'audio/' and trashed = false",
                                fields: "id,name,mimeType,size,parents,modifiedTime") { page in
            for f in page {
                if var t = old[f.id], t.modified == f.modifiedTime {
                    t.name = f.name; t.parent = f.parents?.first
                    found.append(t)
                } else {
                    found.append(Track(id: f.id, name: f.name, mime: f.mimeType ?? "", size: Int(f.size ?? "") ?? 0,
                                       parent: f.parents?.first, modified: f.modifiedTime))
                }
            }
            await MainActor.run { self.status = "Finding music… \(found.count)" }
        }
        var newCovers: [String: String] = [:]
        let q = "mimeType contains 'image/' and trashed = false and (name contains 'cover' or name contains 'Cover' or name contains 'folder' or name contains 'Folder' or name contains 'front' or name contains 'Front' or name contains 'album' or name contains 'AlbumArt')"
        try? await Drive.listAll(q: q, fields: "id,name,parents") { page in
            for f in page { if let p = f.parents?.first, newCovers[p] == nil { newCovers[p] = f.id } }
        }
        folders = newFolders
        tracks = found
        covers = newCovers
        lastSync = Date()
        rebuild()
        save()
    }

    private func scanTags() async {
        let todo = tracks.filter { !$0.scanned && $0.size > 0 }
        guard !todo.isEmpty else { return }
        var done = 0
        var pending: [String: (Tags?)] = [:]
        await withTaskGroup(of: (String, Tags?, Bool).self) { group in
            var next = 0
            let work: @Sendable (Track) async -> (String, Tags?, Bool) = { t in
                do {
                    let tags = try await TagReader.read(size: t.size) { from, to in try await Drive.range(t.id, from: from, to: to) }
                    return (t.id, tags, true)
                } catch {
                    return (t.id, nil, false) // network trouble: try again on the next sync
                }
            }
            while next < min(4, todo.count) { let t = todo[next]; group.addTask(priority: .utility) { await work(t) }; next += 1 }
            while let (id, tags, ok) = await group.next() {
                if ok { pending.updateValue(tags, forKey: id) }
                done += 1
                status = "Reading tags… \(done) of \(todo.count)"
                if pending.count >= 40 { apply(pending); pending.removeAll() }
                if next < todo.count { let t = todo[next]; group.addTask(priority: .utility) { await work(t) }; next += 1 }
            }
        }
        apply(pending)
        save()
    }

    private func apply(_ results: [String: Tags?]) {
        guard !results.isEmpty else { return }
        var artToSave: [(String, Data)] = []
        tracks = tracks.map { t in
            guard let r = results[t.id] else { return t }
            var t = t
            t.scanned = true
            if let tags = r {
                func n(_ s: String?) -> String? { s?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
                t.title = n(tags.title); t.artist = n(tags.artist); t.album = n(tags.album)
                t.albumArtist = n(tags.albumArtist); t.genre = n(tags.genre)
                t.track = tags.track; t.disc = tags.disc
                if let art = tags.art { artToSave.append((t.albumKey, art)) }
            }
            return t
        }
        for (key, data) in artToSave where !ArtStore.shared.has(key) { ArtStore.shared.store(data, for: key) }
        rebuild()
    }

    private func fillFolderArt() async {
        for album in albums where !ArtStore.shared.has(album.id) {
            guard let parent = album.tracks.first?.parent, let img = covers[parent] else { continue }
            if let data = try? await Drive.get(Drive.mediaURL(img)) {
                ArtStore.shared.store(data, for: album.id)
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
