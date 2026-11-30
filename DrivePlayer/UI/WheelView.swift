import SwiftUI

/// iPod click wheel: rotate on the ring to scroll (24 steps per turn), press the four
/// ring buttons or the centre button, hold for secondary actions.
struct WheelView: View {
    let nav: Nav
    let diameter: CGFloat
    let u: Unit

    enum Region { case center, menu, next, play, prev }

    @State private var pressed: Region?
    @State private var t = Tracker()

    private final class Tracker {
        var active = false, ignored = false, onRing = false, moved = false, held = false
        var lastAngle: Double = 0, accum: Double = 0, travel: Double = 0
        var region: Region = .center
        var lastStep = Date.distantPast
        var holdTask: Task<Void, Never>?
    }

    private let stepDegrees = 15.0
    private var R: CGFloat { diameter / 2 }
    private var r: CGFloat { R * 0.37 }

    var body: some View {
        let mid = (R + r) / 2
        let fg = Color(hex: 0xE5E5EA)
        let glyph = Font.system(size: u(11), weight: .bold)
        ZStack {
            Circle().fill(RadialGradient(colors: [Color(hex: 0x3A3A3C), Color(hex: 0x1C1C1E)],
                                         center: UnitPoint(x: 0.5, y: 0.35), startRadius: 0, endRadius: R * 1.3))
            Circle().stroke(Color(hex: 0x48484A), lineWidth: 1)
            if let p = pressed, p != .center {
                Quadrant(start: start(p)).fill(Color.white.opacity(0.13))
            }
            Circle().fill(Color.black).frame(width: 2 * r + 4, height: 2 * r + 4)
            Circle().fill(RadialGradient(colors: [pressed == .center ? Color(hex: 0x2C2C2E) : Color(hex: 0x48484A), Color(hex: 0x2C2C2E)],
                                         center: UnitPoint(x: 0.5, y: 0.3), startRadius: 0, endRadius: r * 1.4))
                .frame(width: 2 * r, height: 2 * r)
            Text("MENU").font(.system(size: u(12.5), weight: .semibold)).foregroundStyle(fg).offset(y: -mid)
            Image(systemName: "forward.end.fill").font(glyph).foregroundStyle(fg).offset(x: mid)
            Image(systemName: "backward.end.fill").font(glyph).foregroundStyle(fg).offset(x: -mid)
            Image(systemName: "playpause.fill").font(glyph).foregroundStyle(fg).offset(y: mid)
        }
        .frame(width: diameter, height: diameter)
        .contentShape(Circle().inset(by: -u(16)))
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged(changed)
            .onEnded { _ in ended() })
        .accessibilityElement()
        .accessibilityLabel("Click wheel")
    }

    private func start(_ p: Region) -> Double {
        switch p { case .menu: return 225; case .next: return 315; case .play: return 45; default: return 135 }
    }

    private func angle(_ p: CGPoint) -> Double { atan2(Double(p.y - R), Double(p.x - R)) * 180 / .pi }

    private func region(_ a: Double) -> Region {
        if a >= -135 && a < -45 { return .menu }
        if a >= -45 && a < 45 { return .next }
        if a >= 45 && a < 135 { return .play }
        return .prev
    }

    private func changed(_ v: DragGesture.Value) {
        let p = v.location
        let dist = hypot(p.x - R, p.y - R)
        if !t.active {
            t.active = true; t.moved = false; t.held = false; t.accum = 0; t.travel = 0
            t.ignored = dist > R + u(16)
            if t.ignored { return }
            t.onRing = dist > r
            t.lastAngle = angle(p)
            t.region = t.onRing ? region(t.lastAngle) : .center
            pressed = t.region
            let reg = t.region
            t.holdTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, !t.moved else { return }
                t.held = true
                switch reg {
                case .center: nav.holdCenter()
                case .menu: nav.holdMenu()
                case .next, .prev:
                    let dir = reg == .next ? 1 : -1
                    while !Task.isCancelled {
                        nav.seekHold(dir)
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                case .play: break
                }
            }
            return
        }
        guard !t.ignored, t.onRing else { return }
        let a = angle(p)
        var d = a - t.lastAngle
        if d > 180 { d -= 360 } else if d < -180 { d += 360 }
        t.lastAngle = a
        t.travel += abs(d)
        if !t.moved, t.travel > 8 {
            t.moved = true
            t.holdTask?.cancel()
            pressed = nil
        }
        guard t.moved else { return }
        t.accum += d
        while abs(t.accum) >= stepDegrees {
            let dir = t.accum > 0 ? 1 : -1
            t.accum -= Double(dir) * stepDegrees
            let now = Date()
            let dt = now.timeIntervalSince(t.lastStep)
            t.lastStep = now
            // acceleration for long lists
            let accel = nav.current.kind == .list || (nav.current.kind == .nowPlaying && nav.nowPlayingMode == 1)
            let mult = accel ? (dt < 0.03 ? 4 : dt < 0.06 ? 2 : 1) : 1
            nav.scroll(dir * mult)
        }
    }

    private func ended() {
        defer {
            t.active = false
            t.holdTask?.cancel(); t.holdTask = nil
            pressed = nil
        }
        guard !t.ignored, !t.moved, !t.held else { return }
        switch t.region {
        case .center: nav.select()
        case .menu: nav.menu()
        case .play: nav.playPause()
        case .next: nav.nextTrack()
        case .prev: nav.previousTrack()
        }
    }
}

private struct Quadrant: Shape {
    let start: Double
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        p.move(to: c)
        p.addArc(center: c, radius: rect.width / 2, startAngle: .degrees(start), endAngle: .degrees(start + 90), clockwise: false)
        p.closeSubpath()
        return p
    }
}
