import SwiftUI

enum Palette {
    static let surface = dynamic(0xFFFFFF, 0x191919)
    static let ink = dynamic(0x191919, 0xEFEFEF)
    static let secondary = dynamic(0x666666, 0x9C9C9C)
    static let grid = dynamic(0xE4E4E2, 0x2F2F2E)
    static let error = dynamic(0xC62F31, 0xEB6263)

    /// 계열 색. 순서가 색각 이상에서도 구분되도록 검증된 순서이므로 바꾸지 않는다.
    static let series = [
        dynamic(0x257DE0, 0x338CED), dynamic(0xF47230, 0xE76624), dynamic(0x00B894, 0x00A888), dynamic(0xF2A600, 0xD28E05),
        dynamic(0xEE7FAC, 0xE24D8B), dynamic(0x008A17, 0x0AAC23), dynamic(0x6A4CE2, 0x9887EF), dynamic(0xEC4647, 0xEB6263),
    ]

    private static func dynamic(_ light: Int, _ dark: Int) -> Color {
        func color(_ hex: Int) -> NSColor {
            NSColor(srgbRed: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? color(dark) : color(light) })
    }
}
