import SwiftUI

struct NowPlayingView: View {
    @ObservedObject var nav: Nav
    @ObservedObject var player = Player.shared
    @ObservedObject var volume = Volume.shared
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

    private enum Show { case progress, volume, scrub }
    private var show: Show {
        if nav.nowPlayingMode == 1 { return .scrub }
        return Date() < nav.volumeShownUntil ? .volume : .progress
    }

    private var label: String {
        switch show {
        case .progress: return "\(player.index + 1) of \(player.queue.count)"
        case .volume: return "Volume"
        case .scrub: return "Scrubbing"
        }
    }

    @ViewBuilder private var bar: some View {
        let h = u(5)
        let s = show
        let frac: CGFloat = s == .volume ? CGFloat(volume.level)
            : CGFloat(player.duration > 0 ? min(1, max(0, player.position / player.duration)) : 0)
        HStack(spacing: u(8)) {
            if s == .volume {
                Image(systemName: "speaker.fill").font(.system(size: u(9))).foregroundStyle(Theme.label2).frame(width: u(34))
            } else {
                Text(fmt(player.position)).font(.system(size: u(11)).monospacedDigit()).foregroundStyle(Theme.label2).frame(width: u(34))
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.fill)
                    Capsule().fill(s == .scrub ? Theme.orange : Theme.blue).frame(width: max(h, g.size.width * frac))
                    if s == .scrub {
                        Circle().fill(.white).frame(width: u(9), height: u(9)).offset(x: g.size.width * frac - u(4.5))
                    }
                }
                .frame(height: h).frame(maxHeight: .infinity)
            }
            .frame(height: u(10))
            if s == .volume {
                Image(systemName: "speaker.wave.3.fill").font(.system(size: u(9))).foregroundStyle(Theme.label2).frame(width: u(34))
            } else {
                Text("-" + fmt(max(0, player.duration - player.position))).font(.system(size: u(11)).monospacedDigit())
                    .foregroundStyle(Theme.label2).frame(width: u(34))
            }
        }
    }

    private func fmt(_ s: Double) -> String {
        guard s.isFinite else { return "0:00" }
        let i = Int(s); return "\(i / 60):" + String(format: "%02d", i % 60)
    }
}
