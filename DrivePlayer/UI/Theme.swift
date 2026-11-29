import SwiftUI

/// Dark HIG palette shared with the Android version.
enum Theme {
    static let background = Color.black
    static let grouped = Color(hex: 0x1C1C1E)
    static let elevated = Color(hex: 0x2C2C2E)
    static let fill = Color(hex: 0x3A3A3C)
    static let separator = Color(hex: 0x38383A)
    static let label = Color.white
    static let label2 = Color(hex: 0x98989F)
    static let label3 = Color(hex: 0x58585E)
    static let blue = Color(hex: 0x0A84FF)
    static let green = Color(hex: 0x30D158)
    static let orange = Color(hex: 0xFF9F0A)
    static let pink = Color(hex: 0xFF375F)
    static let selection = LinearGradient(colors: [Color(hex: 0x3D8BFF), Color(hex: 0x0A60D8)], startPoint: .top, endPoint: .bottom)
    static let titleBar = LinearGradient(colors: [Color(hex: 0x2C2C2E), Color(hex: 0x1C1C1E)], startPoint: .top, endPoint: .bottom)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255, opacity: 1)
    }
}

/// Size unit: 1 "dp" of the Android layout, scaled to the phone's width (320 dp across).
struct Unit {
    let u: CGFloat
    init(width: CGFloat) { u = max(1, min(1.6, width / 320)) }
    func callAsFunction(_ v: CGFloat) -> CGFloat { v * u }
}
