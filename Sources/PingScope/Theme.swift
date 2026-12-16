import SwiftUI
import PingScopeCore

enum Theme {
    static let window = Color(red: 0.086, green: 0.086, blue: 0.094)
    static let sidebar = Color(red: 0.098, green: 0.098, blue: 0.110)
    static let plot = Color(red: 0.067, green: 0.067, blue: 0.078)
    static let logBackground = Color(red: 0.055, green: 0.055, blue: 0.063)
    static let separator = Color.white.opacity(0.08)
    static let label = Color.white.opacity(0.90)
    static let secondary = Color.white.opacity(0.46)
    static let header = Color.white.opacity(0.38)
    static let loss = Color(red: 0.90, green: 0.23, blue: 0.21)
    static let partial = Color(red: 0.96, green: 0.55, blue: 0.18)
    static let accent = Color(red: 0.36, green: 0.51, blue: 0.96)
    static let spike = Color(red: 0.98, green: 0.78, blue: 0.28)
    static let corp = Color(red: 0.96, green: 0.62, blue: 0.28)
    static let general = Color(red: 0.95, green: 0.33, blue: 0.31)
    static let mixed = Color(red: 0.93, green: 0.55, blue: 0.34)
    static let single = Color.white.opacity(0.55)
    static let segment = Color(red: 0.62, green: 0.86, blue: 0.55)
    static let labelWidth: CGFloat = 148
    static let rowHeight: CGFloat = 58
    static let logHeight: CGFloat = 148

    static func tone(_ tone: LogTone) -> Color {
        switch tone {
        case .corp: return corp
        case .general: return general
        case .segment: return segment
        case .spike: return spike
        case .single: return single
        case .mixed: return mixed
        }
    }
}

extension Color {
    init(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        var value: UInt64 = 0
        Scanner(string: text).scanHexInt64(&value)
        guard text.count == 6 else {
            self.init(red: 0.53, green: 0.53, blue: 0.55)
            return
        }
        let red = Double((value >> 16) & 0xFF) / 255
        let green = Double((value >> 8) & 0xFF) / 255
        let blue = Double(value & 0xFF) / 255
        self.init(red: red, green: green, blue: blue)
    }
}
