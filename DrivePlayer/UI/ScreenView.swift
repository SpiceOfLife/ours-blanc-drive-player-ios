import SwiftUI
import Combine

/// The iPod screen: title bar plus the current page. It ignores touches — the wheel is the only input.
struct ScreenView: View {
    @ObservedObject var nav: Nav
    @ObservedObject var dl = Downloads.shared
    @ObservedObject var player = Player.shared
    @ObservedObject var revisions = LibraryRevision.shared
    let u: Unit

    var body: some View {
        VStack(spacing: 0) {
            TitleBar(title: nav.current.title, u: u)
            GeometryReader { geo in
                ZStack {
                    pageView(nav.current, size: geo.size)
                        .id(nav.current.id)
                        .transition(.asymmetric(insertion: .move(edge: nav.forward ? .trailing : .leading),
                                                removal: .move(edge: nav.forward ? .leading : .trailing)))
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
            // below the list (not on top of it), so it never covers a row
            if nav.stack.count == 1 { LibraryStatusBar(u: u) }
        }
        .background(Color.black)
        .overlay(alignment: .bottom) {
            if let b = nav.banner {
                Text(b).font(.system(size: u(12), weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, u(12)).padding(.vertical, u(6))
                    .background(Capsule().fill(Theme.elevated))
                    .padding(.bottom, u(8))
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: nav.banner)
        .clipShape(RoundedRectangle(cornerRadius: u(6), style: .continuous))
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func pageView(_ p: Page, size: CGSize) -> some View {
        switch p.kind {
        case .list: ListPage(nav: nav, page: p, rows: nav.rows(p), size: size, u: u)
        case .nowPlaying: NowPlayingView(nav: nav, u: u)
        }
    }
}

struct TitleBar: View {
    let title: String
    let u: Unit
    @ObservedObject var player = Player.shared
    @State private var battery = UIDevice.current.batteryLevel

    var body: some View {
        ZStack {
            Theme.titleBar
            HStack(spacing: u(6)) {
                if player.current != nil {
                    Image(systemName: player.isPlaying ? "play.fill" : "pause.fill")
                        .font(.system(size: u(9), weight: .bold))
                        .foregroundStyle(player.isPlaying ? Theme.blue : Theme.label2)
                }
                Spacer()
                TimelineView(.periodic(from: .now, by: 10)) { ctx in
                    Text(ctx.date, format: .dateTime.hour().minute())
                        .font(.system(size: u(11)).monospacedDigit()).foregroundStyle(Theme.label2)
                }
                batteryIcon
            }
            .padding(.horizontal, u(9))
            Text(title).font(.system(size: u(13), weight: .semibold)).foregroundStyle(.white)
                .lineLimit(1).padding(.horizontal, u(64))
        }
        .frame(height: u(24))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.separator).frame(height: 1) }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
            battery = UIDevice.current.batteryLevel
        }
    }

    private var batteryIcon: some View {
        let level = battery < 0 ? 1 : CGFloat(battery)
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: u(2)).stroke(Theme.label2, lineWidth: 1).frame(width: u(20), height: u(9))
            RoundedRectangle(cornerRadius: u(1))
                .fill(level < 0.2 ? Theme.pink : Theme.green)
                .frame(width: max(u(1), u(16.4) * level), height: u(5.4)).padding(.leading, u(1.8))
        }
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.label2).frame(width: u(1.5), height: u(4)).offset(x: u(1.5)) }
    }
}

struct ListPage: View {
    @ObservedObject var nav: Nav
    let page: Page
    let rows: [Row]
    let size: CGSize
    let u: Unit

    var rowH: CGFloat { u(page.tall ? 46 : 30) }
    var visible: Int { max(1, Int(size.height / rowH)) }

    var body: some View {
        let scroll = rows.count > visible
        let lo = max(0, page.top - 2), hi = min(rows.count, page.top + visible + 2)
        ZStack(alignment: .topLeading) {
            ForEach(lo..<hi, id: \.self) { i in
                RowView(row: rows[i], selected: i == page.sel, tall: page.tall, first: i == page.top, u: u)
                    .frame(width: size.width - (scroll ? u(10) : 0), height: rowH)
                    .offset(y: CGFloat(i - page.top) * rowH)
            }
            if scroll {
                let track = size.height - u(4)
                let thumb = max(u(16), track * CGFloat(visible) / CGFloat(rows.count))
                let pos = CGFloat(page.top) / CGFloat(max(1, rows.count - visible))
                ZStack(alignment: .top) {
                    Capsule().fill(Theme.elevated).frame(width: u(4), height: track)
                    Capsule().fill(Theme.label2).frame(width: u(4), height: thumb).offset(y: (track - thumb) * min(1, pos))
                }
                .offset(x: size.width - u(7), y: u(2))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .onAppear { nav.visibleRows = visible }
        .onChange(of: visible) { _, v in nav.visibleRows = v }
    }
}

struct RowView: View {
    let row: Row
    let selected: Bool
    let tall: Bool
    let first: Bool
    let u: Unit

    var body: some View {
        HStack(spacing: u(8)) {
            if tall {
                ArtView(key: row.artKey, u: u).frame(width: u(38), height: u(38))
            }
            if tall {
                VStack(alignment: .leading, spacing: u(1)) {
                    Text(row.text).font(.system(size: u(15), weight: selected ? .semibold : .regular)).foregroundStyle(textColor)
                    if let d = row.detail {
                        Text(d).font(.system(size: u(12))).foregroundStyle(selected ? Color.white.opacity(0.85) : Theme.label2)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            } else {
                Text(row.text).font(.system(size: u(15), weight: selected ? .semibold : .regular)).foregroundStyle(textColor)
                    .lineLimit(1).layoutPriority(1)
                Spacer(minLength: u(4))
                if let d = row.detail {
                    Text(d).font(.system(size: u(12))).foregroundStyle(selected ? Color.white.opacity(0.85) : Theme.label2).lineLimit(1)
                }
            }
            switch row.dot {
            case .saved: Circle().fill(selected ? .white : Theme.green).frame(width: u(7), height: u(7))
            case .pending: Circle().stroke(selected ? .white : Theme.orange, lineWidth: u(1.5)).frame(width: u(7), height: u(7))
            case .none: EmptyView()
            }
            if row.chevron {
                Image(systemName: "chevron.right").font(.system(size: u(11), weight: .semibold))
                    .foregroundStyle(selected ? .white : Theme.label3)
            }
        }
        .padding(.leading, u(tall ? 6 : 10)).padding(.trailing, u(10))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background {
            if selected { Theme.selection }
        }
        .overlay(alignment: .top) {
            if !selected && !first { Rectangle().fill(Theme.grouped).frame(height: 1).padding(.leading, u(10)) }
        }
    }

    private var textColor: Color { selected ? .white : (row.dim ? Theme.label3 : Theme.label) }
}

/// Library changes that affect what's drawn (not the progress text), so views don't redraw on every status tick.
@MainActor
final class LibraryRevision: ObservableObject {
    static let shared = LibraryRevision()
    @Published private(set) var value = 0
    @Published private(set) var busy = false
    private var bag: [Any] = []
    init() {
        bag.append(Library.shared.$revision.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] v in self?.value = v })
        bag.append(Library.shared.$busy.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] v in self?.busy = v })
    }
}

struct LibraryStatusBar: View {
    let u: Unit
    @ObservedObject var lib = Library.shared

    var body: some View {
        if lib.busy || !lib.status.isEmpty {
            HStack(spacing: u(6)) {
                if lib.busy { ProgressView().controlSize(.mini).tint(Theme.label2) }
                Text(lib.status.isEmpty ? "Updating library…" : lib.status)
                    .font(.system(size: u(11)).monospacedDigit()).foregroundStyle(Theme.label2).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, u(10)).frame(height: u(20))
            .background(Theme.grouped)
            .overlay(alignment: .top) { Rectangle().fill(Theme.separator).frame(height: 1) }
        }
    }
}

struct ArtView: View {
    let key: String?
    let u: Unit
    @ObservedObject var rev = LibraryRevision.shared // re-check when new art arrives
    @State private var loaded: UIImage?
    @State private var loadedKey: String?

    var body: some View {
        let img = (loadedKey == key ? loaded : nil) ?? key.flatMap { ArtStore.shared.cached($0) }
        Group {
            if let img {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Theme.elevated, Theme.grouped], startPoint: .top, endPoint: .bottom)
                    Image(systemName: "music.note").font(.system(size: u(14))).foregroundStyle(Theme.label3)
                }
            }
        }
        .clipped()
        .task(id: "\(key ?? "")#\(img == nil ? rev.value : -1)") {
            guard let key, img == nil, ArtStore.shared.has(key) else { return }
            let i = await Task.detached(priority: .userInitiated) { ArtStore.shared.image(key) }.value
            loaded = i; loadedKey = key
        }
    }
}
