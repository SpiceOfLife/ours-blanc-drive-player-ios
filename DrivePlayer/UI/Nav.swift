import SwiftUI

enum Dot: Equatable { case none, saved, pending }

struct Row: Identifiable {
    var id: String
    var text: String
    var detail: String? = nil
    var artKey: String? = nil
    var chevron = false
    var dot: Dot = .none
    var dim = false
    /// Tracks this row stands for: enables the hold-centre options menu.
    var tracks: (() -> [Track])? = nil
    var action: (() -> Void)? = nil
}

struct Page: Identifiable {
    enum Kind { case list, nowPlaying }
    let id = UUID()
    var title: String
    var kind: Kind = .list
    var tall = false
    var build: () -> [Row] = { [] }
    var sel = 0
    var top = 0
}

/// iPod-style page stack driven only by the click wheel.
@MainActor
final class Nav: ObservableObject {
    @Published private(set) var stack: [Page] = []
    @Published private(set) var forward = true
    @Published var nowPlayingMode = 0 // 0 volume, 1 scrub, 2 speed, 3 A-B loop
    @Published var banner: String?
    @Published var volumeShownUntil = Date.distantPast
    @Published private(set) var settingsRev = 0

    var visibleRows = 8
    private var cache: [UUID: (Int, [Row])] = [:]

    private let lib = Library.shared
    private let player = Player.shared
    private let dl = Downloads.shared

    init() { stack = [rootPage()] }

    var current: Page { stack[stack.count - 1] }

    // MARK: rows

    private var changeKey: Int {
        var h = Hasher()
        h.combine(lib.revision); h.combine(lib.busy)
        h.combine(dl.saved.count); h.combine(dl.queue.count)
        for (k, v) in dl.active { h.combine(k); h.combine(Int(v * 10)) }
        h.combine(player.current?.id); h.combine(settingsRev); h.combine(player.shuffle); h.combine(player.repeatMode)
        h.combine(player.loopA != nil); h.combine(player.rate)
        h.combine(ChordStore.shared.chart.count)
        let st = StemStore.shared
        h.combine(st.enabledStems.sorted()); h.combine(st.mixerOn); h.combine(st.jobTrack); h.combine(Int(st.progress * 20))
        h.combine(Auth.shared.isSignedIn)
        return h.finalize()
    }

    func rows(_ p: Page) -> [Row] {
        let key = changeKey
        if let c = cache[p.id], c.0 == key { return c.1 }
        let r = p.build()
        cache[p.id] = (key, r)
        return r
    }

    // MARK: stack

    func push(_ p: Page) {
        forward = true
        withAnimation(.easeInOut(duration: 0.22)) { stack.append(p) }
    }

    func pop() {
        guard stack.count > 1 else { return }
        forward = false
        withAnimation(.easeInOut(duration: 0.22)) { _ = stack.popLast() }
        cache = cache.filter { k, _ in stack.contains { $0.id == k } }
        clampSelection()
    }

    func popToRoot() {
        guard stack.count > 1 else { return }
        forward = false
        withAnimation(.easeInOut(duration: 0.22)) { stack = [stack[0]] }
        clampSelection()
    }

    func showNowPlaying() {
        guard player.current != nil else { return }
        if current.kind == .nowPlaying { return }
        nowPlayingMode = 0
        push(Page(title: "Now Playing", kind: .nowPlaying))
    }

    private func clampSelection() {
        var p = stack[stack.count - 1]
        let n = rows(p).count
        p.sel = max(0, min(p.sel, n - 1))
        p.top = max(0, min(p.top, max(0, n - visibleRows)))
        stack[stack.count - 1] = p
    }

    func flash(_ s: String) {
        banner = s
        Task { try? await Task.sleep(nanoseconds: 2_500_000_000); if banner == s { banner = nil } }
    }

    // MARK: wheel

    func scroll(_ steps: Int) {
        guard steps != 0 else { return }
        if current.kind == .nowPlaying {
            Feedback.shared.tick()
            switch nowPlayingMode {
            case 0: Volume.shared.step(steps); volumeShownUntil = Date().addingTimeInterval(1.5)
            case 1: player.scrub(steps: steps)
            case 2: player.setRate(player.rate + Float(steps) * 0.05)
            default: player.nudgeLoop(steps)
            }
            return
        }
        var p = current
        let n = rows(p).count
        guard n > 0 else { return }
        let s = max(0, min(n - 1, p.sel + steps))
        guard s != p.sel else { return }
        p.sel = s
        if s < p.top { p.top = s }
        if s >= p.top + visibleRows { p.top = s - visibleRows + 1 }
        Feedback.shared.tick()
        withAnimation(.easeOut(duration: 0.08)) { stack[stack.count - 1] = p }
    }

    func select() {
        Feedback.shared.click()
        if current.kind == .nowPlaying { nowPlayingMode = (nowPlayingMode + 1) % 4; return }
        let r = rows(current)
        guard r.indices.contains(current.sel) else { return }
        r[current.sel].action?()
    }

    func holdCenter() {
        Feedback.shared.click()
        if current.kind == .nowPlaying {
            if let t = player.current { push(optionsPage(title: t.displayTitle, tracks: { [t] }, nowPlaying: true)) }
            return
        }
        let r = rows(current)
        guard r.indices.contains(current.sel), let tracks = r[current.sel].tracks else { return }
        push(optionsPage(title: r[current.sel].text, tracks: tracks))
    }

    func menu() { Feedback.shared.click(); pop() }
    func holdMenu() { Feedback.shared.click(); popToRoot() }
    func playPause() {
        Feedback.shared.click()
        if player.current == nil { return }
        player.toggle()
    }
    private var abMode: Bool { current.kind == .nowPlaying && nowPlayingMode == 3 }
    func nextTrack() { Feedback.shared.click(); if abMode { player.setB() } else { player.next() } }
    func previousTrack() { Feedback.shared.click(); if abMode { player.setA() } else { player.previous() } }
    func seekHold(_ dir: Int) { if !abMode { player.seek(by: Double(dir) * 5) } }

    // MARK: actions

    private func play(_ tracks: [Track], _ i: Int = 0, shuffled: Bool = false) {
        guard !tracks.isEmpty else { return }
        player.play(tracks, at: i, shuffled: shuffled)
        showNowPlaying()
    }

    private func dot(_ t: Track) -> Dot {
        if t.id.hasPrefix("L:") { return .saved }
        switch dl.state(t.id) {
        case .saved: return .saved
        case .queued, .downloading: return .pending
        case .none: return .none
        }
    }

    private func songRows(_ tracks: [Track], detail: (Track) -> String? = { $0.displayArtist }, prefix: String = "s") -> [Row] {
        tracks.enumerated().map { i, t in
            Row(id: "\(prefix)\(t.id)", text: t.displayTitle, detail: detail(t), dot: dot(t),
                tracks: { [t] }, action: { [self] in self.play(tracks, i) })
        }
    }

    private func albumRows(_ albums: [Album], showArtist: Bool = true) -> [Row] {
        albums.map { a in
            Row(id: "a" + a.id, text: a.title, detail: showArtist ? a.artist : "\(a.tracks.count) songs", artKey: a.id,
                chevron: true, tracks: { a.tracks },
                action: { [self] in self.push(self.albumPage(a)) })
        }
    }

    // MARK: pages

    private func rootPage() -> Page {
        Page(title: "Music") { [self] in
            var r: [Row] = []
            if player.current != nil {
                r.append(Row(id: "np", text: "Now Playing", chevron: true, action: { [self] in self.showNowPlaying() }))
            }
            if !Auth.shared.isSignedIn && !lib.driveOff {
                r.append(Row(id: "signin", text: "Sign in with Google", chevron: true, action: { [self] in self.signIn() }))
            }
            guard Auth.shared.isSignedIn || lib.hasLocalFolder else {
                r.append(Row(id: "localonly", text: "Use Music on This iPhone", chevron: true, action: { [self] in self.push(self.localFolderPage()) }))
                r.append(Row(id: "settings", text: "Settings", chevron: true, action: { [self] in self.push(self.settingsPage()) }))
                return r
            }
            if !lib.musicFolderChosen {
                r.append(Row(id: "choose", text: "Choose Music Folder", chevron: true,
                             action: { [self] in self.push(self.folderPicker("root", "My Drive")) }))
            }
            r += [
                Row(id: "playlists", text: "Playlists", chevron: true, action: { [self] in self.push(self.playlistsPage()) }),
                Row(id: "artists", text: "Artists", chevron: true, action: { [self] in self.push(self.artistsPage()) }),
                Row(id: "albums", text: "Albums", chevron: true, action: { [self] in
                    self.push(Page(title: "Albums", tall: true) { [self] in self.albumRows(self.lib.albums) }) }),
                Row(id: "songs", text: "Songs", chevron: true, action: { [self] in
                    self.push(Page(title: "Songs") { [self] in self.songRows(self.lib.songs) }) }),
                Row(id: "genres", text: "Genres", chevron: true, action: { [self] in self.push(self.genresPage()) }),
                Row(id: "folders", text: "Folders", chevron: true, action: { [self] in self.push(self.folderPage(nil, "Folders")) }),
                Row(id: "downloaded", text: "Downloaded", chevron: true, action: { [self] in self.push(self.downloadedPage()) }),
                Row(id: "shuffle", text: "Shuffle Songs", action: { [self] in self.play(self.lib.songs, shuffled: true) }),
                Row(id: "settings", text: "Settings", chevron: true, action: { [self] in self.push(self.settingsPage()) }),
            ]
            if !lib.busy && lib.tracks.isEmpty {
                r.append(Row(id: "status", text: "No music found yet", dim: true))
            }
            return r
        }
    }

    private func playlistsPage() -> Page {
        Page(title: "Playlists") { [self] in
            let otg = OnTheGo.tracks()
            let recent = Array(lib.tracks.sorted { ($0.modified ?? "") > ($1.modified ?? "") }.prefix(100))
            return [
                Row(id: "otg", text: "On-The-Go", detail: "\(otg.count)", chevron: true, tracks: { OnTheGo.tracks() },
                    action: { [self] in self.push(Page(title: "On-The-Go") { [self] in
                        let t = OnTheGo.tracks()
                        var r = self.songRows(t)
                        if !t.isEmpty { r.append(Row(id: "clear", text: "Clear Playlist", action: { [self] in OnTheGo.clear(); self.settingsRev += 1; self.pop() })) }
                        if t.isEmpty { r.append(Row(id: "empty", text: "Hold the centre button on a song to add it", dim: true)) }
                        return r
                    }) }),
                Row(id: "recent", text: "Recently Added", chevron: true, tracks: { recent },
                    action: { [self] in self.push(Page(title: "Recently Added") { [self] in self.songRows(recent) }) }),
            ]
        }
    }

    private func artistsPage() -> Page {
        Page(title: "Artists") { [self] in
            lib.artists.map { a in
                Row(id: "ar" + a.name, text: a.name, chevron: true, tracks: { a.tracks }, action: { [self] in
                    self.push(Page(title: a.name, tall: true) { [self] in
                        let cur = self.lib.artists.first { $0.name == a.name } ?? a
                        var r = [Row(id: "all", text: "All Songs", detail: "\(cur.tracks.count)", chevron: true, tracks: { cur.tracks },
                                     action: { [self] in self.push(Page(title: a.name) { [self] in self.songRows(cur.tracks, detail: { $0.album }) }) })]
                        r += self.albumRows(cur.albums, showArtist: false)
                        return r
                    })
                })
            }
        }
    }

    private func albumPage(_ a: Album) -> Page {
        Page(title: a.title) { [self] in
            let cur = self.lib.albums.first { $0.id == a.id } ?? a
            return self.songRows(cur.tracks, detail: { $0.track > 0 ? "\($0.track)" : nil })
        }
    }

    private func genresPage() -> Page {
        Page(title: "Genres") { [self] in
            let g = lib.genres
            if g.isEmpty { return [Row(id: "none", text: "No genres in your tags", dim: true)] }
            return g.map { name, tracks in
                Row(id: "g" + name, text: name, detail: "\(tracks.count)", chevron: true, tracks: { tracks },
                    action: { [self] in self.push(Page(title: name) { [self] in self.songRows(tracks) }) })
            }
        }
    }

    private func folderPage(_ id: String?, _ title: String) -> Page {
        Page(title: title) { [self] in
            let c = lib.folderContents(id)
            let folders = c.folders.map { f in
                Row(id: "f" + f.id, text: f.name, chevron: true,
                    tracks: { [self] in self.allTracks(in: f.id) },
                    action: { [self] in self.push(self.folderPage(f.id, f.name)) })
            }
            return folders + songRows(c.tracks, detail: { _ in nil })
        }
    }

    private func allTracks(in folder: String) -> [Track] {
        var ids: Set<String> = [folder]
        var changed = true
        while changed {
            changed = false
            for f in lib.folders.values where !ids.contains(f.id) && (f.parent.map({ ids.contains($0) }) ?? false) { ids.insert(f.id); changed = true }
        }
        return lib.tracks.filter { $0.parent.map { ids.contains($0) } == true }
            .sorted { ($0.parent ?? "", $0.disc, $0.track, $0.displayTitle) < ($1.parent ?? "", $1.disc, $1.track, $1.displayTitle) }
    }

    private func downloadedPage() -> Page {
        Page(title: "Downloaded") { [self] in
            let saved = lib.songs.filter { dl.saved.contains($0.id) }
            let albums = lib.albums.compactMap { a -> Album? in
                let t = a.tracks.filter { dl.saved.contains($0.id) }
                return t.isEmpty ? nil : Album(id: a.id, title: a.title, artist: a.artist, tracks: t)
            }
            var r = [
                Row(id: "dalbums", text: "Albums", detail: "\(albums.count)", chevron: true, action: { [self] in
                    self.push(Page(title: "Downloaded", tall: true) { [self] in
                        self.lib.albums.compactMap { a -> Album? in
                            let t = a.tracks.filter { self.dl.saved.contains($0.id) }
                            return t.isEmpty ? nil : Album(id: a.id, title: a.title, artist: a.artist, tracks: t)
                        }.map { a in
                            Row(id: "da" + a.id, text: a.title, detail: a.artist, artKey: a.id, chevron: true, tracks: { a.tracks },
                                action: { [self] in self.push(Page(title: a.title) { [self] in self.songRows(a.tracks) }) })
                        }
                    }) }),
                Row(id: "dsongs", text: "Songs", detail: "\(saved.count)", chevron: true, tracks: { saved }, action: { [self] in
                    self.push(Page(title: "Downloaded") { [self] in self.songRows(self.lib.songs.filter { self.dl.saved.contains($0.id) }) }) }),
            ]
            if dl.pendingCount > 0 {
                let pct = dl.active.values.first.map { " · \(Int($0 * 100))%" } ?? ""
                r.append(Row(id: "dpending", text: "Downloading…", detail: "\(dl.pendingCount) left\(pct)", dot: .pending))
                r.append(Row(id: "dcancel", text: "Cancel Downloads", action: { [self] in self.dl.cancelAll() }))
            }
            if saved.isEmpty && dl.pendingCount == 0 {
                r.append(Row(id: "dhint", text: "Hold the centre button to download", dim: true))
            }
            return r
        }
    }

    private func optionsPage(title: String, tracks: @escaping () -> [Track], nowPlaying: Bool = false) -> Page {
        Page(title: title) { [self] in
            let t = tracks()
            let notSaved = t.filter { !self.dl.saved.contains($0.id) && !$0.id.hasPrefix("L:") }
            let savedHere = t.filter { self.dl.saved.contains($0.id) }
            var r: [Row] = []
            if nowPlaying, let cur = t.first {
                let stems = StemStore.shared
                if stems.jobTrack == cur.id {
                    r.append(Row(id: "ostemcancel", text: "Cancel Stem Separation", detail: "\(Int(stems.progress * 100))%",
                                 action: { [self] in stems.cancel(); self.pop() }))
                } else if stems.hasStems(cur.id) {
                    r.append(Row(id: "ostems", text: "Stem Mixer", chevron: true, action: { [self] in self.push(self.stemMixerPage(cur)) }))
                } else if !stems.isWorking {
                    r.append(Row(id: "ostemsep", text: "Separate Stems (AI)", action: { [self] in
                        stems.separate(cur); self.pop(); self.flash("Separating stems — keep the app open") }))
                }
            }
            if nowPlaying {
                if ChordStore.shared.enabled {
                    r.append(Row(id: "ochart", text: "Chord Chart", detail: "\(ChordStore.shared.chart.count)", chevron: true,
                                 action: { [self] in self.push(self.chordChartPage()) }))
                }
                if self.player.loopA != nil {
                    r.append(Row(id: "oclearab", text: "Clear A-B Loop", action: { [self] in self.player.clearLoop(); self.pop() }))
                }
                if self.player.rate != 1 {
                    r.append(Row(id: "orate", text: "Reset Speed", detail: "\(Int((self.player.rate * 100).rounded()))%",
                                 action: { [self] in self.player.setRate(1); self.pop() }))
                }
            }
            r += [
                Row(id: "oplay", text: "Play", action: { [self] in self.pop(); self.play(t) }),
                Row(id: "oshuffle", text: "Shuffle", action: { [self] in self.pop(); self.play(t, shuffled: true) }),
                Row(id: "ootg", text: "Add to On-The-Go", action: { [self] in
                    OnTheGo.add(t); self.settingsRev += 1; self.pop(); self.flash("Added to On-The-Go") }),
            ]
            if !notSaved.isEmpty {
                r.append(Row(id: "odl", text: t.count == 1 ? "Download" : "Download (\(notSaved.count))", action: { [self] in
                    self.dl.enqueue(notSaved); self.pop(); self.flash("Downloading \(notSaved.count) song\(notSaved.count == 1 ? "" : "s")") }))
            }
            if !savedHere.isEmpty {
                r.append(Row(id: "orm", text: "Remove Download", action: { [self] in
                    self.dl.remove(savedHere); self.pop(); self.flash("Removed from this iPhone") }))
            }
            r.append(Row(id: "ocancel", text: "Cancel", action: { [self] in self.pop() }))
            return r
        }
    }

    private func settingsPage() -> Page {
        Page(title: "Settings") { [self] in
            let fb = Feedback.shared
            let repeatNames = ["Off", "One", "All"]
            var r: [Row] = []
            if Auth.shared.isSignedIn {
                r.append(Row(id: "acct", text: "Account", detail: Auth.shared.account))
                r.append(Row(id: "mfolder", text: "Drive Folder", detail: lib.musicFolderName, chevron: true,
                             action: { [self] in self.push(self.folderPicker("root", "My Drive")) }))
            }
            r.append(Row(id: "lfolder", text: "iPhone Folder", detail: lib.localFolderName ?? "None", chevron: true,
                         action: { [self] in self.push(self.localFolderPage()) }))
            if Auth.shared.isSignedIn || lib.hasLocalFolder {
                r.append(Row(id: "sync2", text: "Update Library", detail: lib.busy ? "Working…" : nil,
                             action: { [self] in self.lib.sync(); self.flash("Updating library…") }))
            }
            r += [
                Row(id: "shuf", text: "Shuffle", detail: player.shuffle ? "On" : "Off", action: { [self] in self.player.shuffle.toggle() }),
                Row(id: "rep", text: "Repeat", detail: repeatNames[player.repeatMode], action: { [self] in self.player.repeatMode = (self.player.repeatMode + 1) % 3 }),
                Row(id: "click", text: "Clicker", detail: fb.clicker ? "On" : "Off", action: { [self] in fb.clicker.toggle(); self.settingsRev += 1 }),
                Row(id: "chords", text: "Chord Analysis", detail: ChordStore.shared.enabled ? "On" : "Off", action: { [self] in
                    ChordStore.shared.enabled.toggle(); self.settingsRev += 1
                    self.flash(ChordStore.shared.enabled ? "Chord analysis on from the next song" : "Chord analysis off") }),
                Row(id: "hapt", text: "Haptics", detail: fb.haptics ? "On" : "Off", action: { [self] in fb.haptics.toggle(); self.settingsRev += 1 }),
            ]
            if !dl.saved.isEmpty {
                r.append(Row(id: "rmall", text: "Remove All Downloads", detail: "\(dl.saved.count) songs", action: { [self] in
                    self.dl.remove(self.lib.tracks.filter { self.dl.saved.contains($0.id) }); self.flash("Downloads removed") }))
            }
            if Auth.shared.isSignedIn {
                r.append(Row(id: "signout", text: "Sign Out", action: { [self] in self.signOut() }))
            }
            let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            r.append(Row(id: "about", text: "Drive Player", detail: "v\(v) · ours blanc", dim: true))
            return r
        }
    }

    // MARK: music folder picker

    private var childCache: [String: [Folder]] = [:]
    private var loadingChildren = Set<String>()

    private func folderPicker(_ id: String, _ name: String) -> Page {
        Page(title: name) { [self] in
            var r: [Row] = []
            if id == "root" {
                r.append(Row(id: "all", text: "Use All of My Drive", action: { [self] in self.chooseFolder(nil, nil) }))
                r.append(Row(id: "local", text: "Music on This iPhone…", chevron: true, action: { [self] in self.push(self.localFolderPage()) }))
                r.append(Row(id: "off", text: "Don't Use Google Drive", action: { [self] in
                    self.player.stop(); self.lib.setDriveOff(); self.settingsRev += 1; self.stack = [self.rootPage()]; self.forward = false
                    self.flash("Google Drive off") }))
            } else {
                r.append(Row(id: "use", text: "Use This Folder", action: { [self] in self.chooseFolder(id, name) }))
            }
            if let kids = childCache[id] {
                r += kids.map { f in
                    Row(id: "pk" + f.id, text: f.name, chevron: true, action: { [self] in self.push(self.folderPicker(f.id, f.name)) })
                }
                if kids.isEmpty { r.append(Row(id: "nokids", text: "No sub-folders", dim: true)) }
            } else {
                r.append(Row(id: "loading", text: "Loading…", dim: true))
                loadChildren(id)
            }
            return r
        }
    }

    private func loadChildren(_ id: String) {
        guard !loadingChildren.contains(id) else { return }
        loadingChildren.insert(id)
        Task {
            let files = (try? await Drive.childFolders(id)) ?? []
            childCache[id] = files.map { Folder(id: $0.id, name: $0.name, parent: id) }
            loadingChildren.remove(id)
            settingsRev += 1
        }
    }

    private func chooseFolder(_ id: String?, _ name: String?) {
        player.stop()
        lib.setMusicFolder(id: id, name: name)
        settingsRev += 1
        stack = [rootPage()]
        forward = false
        flash("Music folder: \(name ?? "All of My Drive")")
    }

    // MARK: stem mixer

    private func stemMixerPage(_ t: Track) -> Page {
        Page(title: "Stem Mixer") { [self] in
            let st = StemStore.shared
            var r: [Row] = []
            if st.mixerOn {
                r += StemStore.stems.map { name in
                    Row(id: "st" + name, text: StemStore.labels[name] ?? name, detail: st.enabledStems.contains(name) ? "On" : "Off",
                        action: { st.toggle(name) })
                }
                r += StemStore.stems.map { name in
                    Row(id: "so" + name, text: "Solo " + (StemStore.labels[name] ?? name), action: { st.solo(name) })
                }
                r.append(Row(id: "stall", text: "All On", action: { st.allOn() }))
                r.append(Row(id: "storig", text: "Play Original", action: { st.setMixer(false) }))
            } else {
                r.append(Row(id: "stuse", text: "Play Stems", action: { st.setMixer(true) }))
            }
            r.append(Row(id: "stdel", text: "Delete Stems", action: { [self] in st.deleteStems(t.id); self.pop(); self.flash("Stems deleted") }))
            return r
        }
    }

    // MARK: chord chart

    private func chordChartPage() -> Page {
        Page(title: "Chord Chart") { [self] in
            let chart = ChordStore.shared.chart
            func fmt(_ t: Double) -> String { let i = Int(t); return "\(i / 60):" + String(format: "%02d", i % 60) }
            var r = chart.enumerated().map { i, e in
                Row(id: "c\(i)", text: e.chord, detail: fmt(e.time), action: { [self] in
                    self.player.seek(to: e.time); self.pop() })
            }
            if r.isEmpty { r.append(Row(id: "cempty", text: "Chords appear here as the song plays", dim: true)) }
            else {
                r.append(Row(id: "cclear", text: "Clear Chord Chart", action: { [self] in
                    ChordStore.shared.clearChart(); self.settingsRev += 1; self.pop() }))
            }
            return r
        }
    }

    // MARK: folder on this iPhone

    private func localFolderPage() -> Page {
        Page(title: "This iPhone") { [self] in
            var r = [
                Row(id: "ldocs", text: "Drive Player Folder", detail: "Files app", action: { [self] in
                    self.useLocal(Library.documentsDir, "Drive Player", documents: true) }),
                Row(id: "lpick", text: "Choose in Files…", chevron: true, action: { [self] in
                    FolderPicker.shared.present { url in
                        guard let url else { return }
                        self.useLocal(url, url.lastPathComponent, documents: false)
                    }
                }),
            ]
            if lib.hasLocalFolder {
                r.append(Row(id: "lnone", text: "Stop Using iPhone Folder", action: { [self] in
                    self.player.stop(); self.lib.setLocalFolder(nil, name: nil); self.settingsRev += 1
                    self.stack = [self.rootPage()]; self.forward = false; self.flash("iPhone folder off") }))
            }
            r.append(Row(id: "lhint", text: "Files › On My iPhone › Drive Player", dim: true))
            return r
        }
    }

    private func useLocal(_ url: URL, _ name: String, documents: Bool) {
        player.stop()
        lib.setLocalFolder(url, name: name, useDocuments: documents)
        settingsRev += 1
        stack = [rootPage()]
        forward = false
        flash("iPhone folder: \(name)")
    }

    // MARK: account

    private func signIn() {
        Task {
            do {
                try await Auth.shared.signIn()
                settingsRev += 1
                stack = [rootPage()]
                push(folderPicker("root", "My Drive"))
            } catch AuthError.cancelled {
            } catch {
                flash(error.localizedDescription)
            }
        }
    }

    private func signOut() {
        Task {
            await Auth.shared.signOut()
            player.stop()
            lib.reset()
            settingsRev += 1
            stack = [rootPage()]
        }
    }
}

/// The On-The-Go playlist (track ids in UserDefaults).
enum OnTheGo {
    @MainActor static func tracks() -> [Track] {
        (UserDefaults.standard.stringArray(forKey: "otg") ?? []).compactMap { Library.shared.track($0) }
    }
    static func add(_ t: [Track]) {
        var ids = UserDefaults.standard.stringArray(forKey: "otg") ?? []
        for x in t where !ids.contains(x.id) { ids.append(x.id) }
        UserDefaults.standard.set(ids, forKey: "otg")
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: "otg") }
}
