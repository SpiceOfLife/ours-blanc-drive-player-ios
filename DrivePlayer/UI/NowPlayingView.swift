import SwiftUI

struct NowPlayingView: View {
    @ObservedObject var nav: Nav
    @ObservedObject var player = Player.shared
    @ObservedObject var volume = Volume.shared
    @ObservedObject var chords = ChordStore.shared
    @ObservedObject var stems = StemStore.shared
    let u: Unit

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in content }
    }

    private var content: some View {
        GeometryReader { geo in
            let pad = u(12)
            let art = min(geo.size.height * 0.62, geo.size.width * 0.42)
            ZStack(alignment: .topLeading) {
                if let t = player.current {
                    HStack(alignment: .top, spacing: pad) {
                        ArtView(key: t.albumKey, u: u).frame(width: art, height: art)
                            .clipShape(RoundedRectangle(cornerRadius: u(3)))
                            .shadow(color: .black.opacity(0.6), radius: u(6), y: u(3))
                        VStack(alignment: .leading, spacing: u(4)) {
                            Text(t.displayTitle).font(.system(size: u(16), weight: .semibold)).foregroundStyle(.white).lineLimit(2)
                            Text(t.displayArtist).font(.system(size: u(13))).foregroundStyle(Theme.label2).lineLimit(1)
                            Text(albumTitle(t)).font(.system(size: u(13))).foregroundStyle(Theme.label2).lineLimit(1)
                            if chords.enabled, !player.loading, player.error == nil {
                                HStack(alignment: .firstTextBaseline, spacing: u(6)) {
                                    Text(chords.chord ?? (player.isPlaying ? "…" : (chords.chartChord(at: player.position) ?? "—")))
                                        .font(.system(size: u(22), weight: .semibold, design: .rounded))
                                        .foregroundStyle(Theme.orange).lineLimit(1).minimumScaleFactor(0.6)
                                    if let k = chords.key {
                                        Text("Key \(k)").font(.system(size: u(10))).foregroundStyle(Theme.label3).lineLimit(1)
                                    }
                                }
                                .padding(.top, u(4))
                            }
                            if stems.isWorking {
                                Text("Stems \(Int(stems.progress * 100))% · \(stems.stage)")
                                    .font(.system(size: u(10))).foregroundStyle(Theme.label2).lineLimit(1)
                            } else if let e = stems.lastError {
                                Text("Stems failed: \(e)").font(.system(size: u(10))).foregroundStyle(Theme.orange).lineLimit(2)
                            } else if player.playingStems {
                                Text("Stems: " + StemStore.stems.filter { stems.enabledStems.contains($0) }
                                        .map { StemStore.labels[$0] ?? $0 }.joined(separator: " · "))
                                    .font(.system(size: u(10))).foregroundStyle(Theme.green).lineLimit(1)
                            }
                            if player.loading {
                                Text("Loading…").font(.system(size: u(11))).foregroundStyle(Theme.label3).padding(.top, u(4))
                            } else if let e = player.error {
                                Text(e).font(.system(size: u(11))).foregroundStyle(Theme.orange).lineLimit(2).padding(.top, u(4))
                            }
                        }
                        .padding(.top, u(4))
                    }
                    .padding(pad)

                    VStack(spacing: u(6)) {
                        Text(label).font(.system(size: u(11))).foregroundStyle(Theme.label2)
                        bar
                    }
                    .padding(.horizontal, pad)
                    .frame(width: geo.size.width)
                    .position(x: geo.size.width / 2, y: geo.size.height - u(26))
                } else {
                    Text("Nothing playing").font(.system(size: u(14))).foregroundStyle(Theme.label3)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }
        }
    }

    private func albumTitle(_ t: Track) -> String {
        Library.shared.albums.first { $0.id == t.albumKey }?.title ?? t.album ?? ""
    }

    private enum Show { case progress, volume, scrub, speed, loop }
    private var show: Show {
        switch nav.nowPlayingMode {
        case 1: return .scrub
        case 2: return .speed
        case 3: return .loop
        default: return Date() < nav.volumeShownUntil ? .volume : .progress
        }
    }

    private var pct: String { "\(Int((player.rate * 100).rounded()))%" }

    private var label: String {
        switch show {
        case .progress:
            var parts = ["\(player.index + 1) of \(player.queue.count)"]
            if player.rate != 1 { parts.append(pct) }
            if player.loopActive { parts.append("A-B") }
            return parts.joined(separator: "  ·  ")
        case .volume: return "Volume"
        case .scrub: return "Scrubbing"
        case .speed: return "Speed  \(pct)"
        case .loop:
            if player.loopActive { return "A-B Loop  ·  turn to fine-tune B" }
            if player.loopA != nil { return "⏭ Set B  ·  turn to fine-tune A" }
            return "⏮ Set A   ⏭ Set B"
        }
    }

    @ViewBuilder private var bar: some View {
        let h = u(5)
        let s = show
        let dur = max(player.duration, 0.001)
        let frac: CGFloat = {
            switch s {
            case .volume: return CGFloat(volume.level)
            case .speed: return CGFloat((player.rate - 0.25) / 1.75)
            default: return CGFloat(player.duration > 0 ? min(1, max(0, player.position / dur)) : 0)
            }
        }()
        HStack(spacing: u(8)) {
            Group {
                switch s {
                case .volume: Image(systemName: "speaker.fill").font(.system(size: u(9)))
                case .speed: Image(systemName: "tortoise.fill").font(.system(size: u(9)))
                default: Text(fmt(player.position)).font(.system(size: u(11)).monospacedDigit())
                }
            }
            .foregroundStyle(Theme.label2).frame(width: u(34))
            GeometryReader { g in
                let w = g.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.fill)
                    if s != .speed, s != .volume, let a = player.loopA {
                        let b = player.loopB ?? player.position
                        Rectangle().fill(Theme.green.opacity(0.35))
                            .frame(width: max(1, w * CGFloat(max(0, b - a) / dur)), height: h)
                            .offset(x: w * CGFloat(a / dur))
                    }
                    Capsule().fill(s == .scrub ? Theme.orange : (s == .loop ? Theme.green : Theme.blue))
                        .frame(width: max(h, w * frac))
                        .opacity(s == .loop ? 0.0 : 1)
                    if s == .scrub || s == .loop {
                        Circle().fill(.white).frame(width: u(9), height: u(9)).offset(x: w * frac - u(4.5))
                    }
                    if s == .speed { // 100 % tick
                        Rectangle().fill(Theme.label2).frame(width: 1, height: u(9)).offset(x: w * CGFloat(0.75 / 1.75))
                    }
                    if s != .speed, s != .volume {
                        if let a = player.loopA { marker("A", x: w * CGFloat(a / dur)) }
                        if let b = player.loopB { marker("B", x: w * CGFloat(b / dur)) }
                    }
                }
                .frame(height: h).frame(maxHeight: .infinity)
            }
            .frame(height: u(18))
            Group {
                switch s {
                case .volume: Image(systemName: "speaker.wave.3.fill").font(.system(size: u(9)))
                case .speed: Image(systemName: "hare.fill").font(.system(size: u(9)))
                default: Text("-" + fmt(max(0, player.duration - player.position))).font(.system(size: u(11)).monospacedDigit())
                }
            }
            .foregroundStyle(Theme.label2).frame(width: u(34))
        }
    }

    private func marker(_ s: String, x: CGFloat) -> some View {
        Text(s).font(.system(size: u(8), weight: .bold)).foregroundStyle(Theme.green)
            .frame(width: u(12)).offset(x: x - u(6), y: -u(9))
    }

    private func fmt(_ s: Double) -> String {
        guard s.isFinite else { return "0:00" }
        let i = Int(s); return "\(i / 60):" + String(format: "%02d", i % 60)
    }
}
