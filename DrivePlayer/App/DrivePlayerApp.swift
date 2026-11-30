import SwiftUI

@main
struct DrivePlayerApp: App {
    @StateObject private var nav = Nav()
    @Environment(\.scenePhase) private var phase

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        _ = Player.shared
    }

    var body: some Scene {
        WindowGroup {
            RootView(nav: nav)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
                .preferredColorScheme(.dark)
                .onChange(of: phase) { _, p in
                    if p == .active, Auth.shared.isSignedIn || Library.shared.hasLocalFolder, Library.shared.musicFolderChosen {
                        let stale = Library.shared.lastSync.map { Date().timeIntervalSince($0) > 6 * 3600 } ?? true
                        if stale || Library.shared.tracks.contains(where: { !$0.scanned }) { Library.shared.sync() }
                    }
                }
        }
    }
}

/// iPod nano layout: the screen on top, a compact click wheel centred in the space below.
struct RootView: View {
    @ObservedObject var nav: Nav

    var body: some View {
        GeometryReader { geo in
            let u = Unit(width: geo.size.width)
            let pad = u(10)
            let screenH = (geo.size.height * 0.47).rounded()
            let below = geo.size.height - screenH - pad
            let wheel = (min(geo.size.width, below) - u(12)) * 0.76
            VStack(spacing: 0) {
                ScreenView(nav: nav, u: u)
                    .frame(height: screenH - pad)
                    .padding([.horizontal, .top], pad)
                Spacer(minLength: 0)
                WheelView(nav: nav, diameter: wheel, u: u)
                Spacer(minLength: 0)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background(Color(hex: 0x0B0B0C))
            .background(HiddenVolumeView().frame(width: 1, height: 1))
        }
        .ignoresSafeArea(edges: .bottom)
    }
}
