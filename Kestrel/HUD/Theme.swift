import SwiftUI

/// Colours, fonts and shared sizes for the HUD (reel 2 "flock camera" look).
enum HUDStyle {
    /// Header, panels and footer redraw at most 15 times a second. Only the box canvas runs at the camera rate.
    static let panelRefresh = 1.0 / 15

    // Text
    static let fg = Color(white: 0.96)
    static let fgDim = Color(white: 0.96).opacity(0.6)
    static let fgFaint = Color(white: 0.96).opacity(0.38)

    // Accents
    static let amber = Color(red: 1.0, green: 0.74, blue: 0.1)
    static let red = Color(red: 1.0, green: 0.22, blue: 0.22)
    static let green = Color(red: 0.36, green: 0.95, blue: 0.48)
    static let signalAmber = Color(red: 1.0, green: 0.62, blue: 0.1)
    static let sky = Color(red: 0.5, green: 0.8, blue: 1.0)

    // Surfaces
    static let panel = Color.black.opacity(0.6)
    static let tab = Color.black.opacity(0.72)
    static let hairline = Color.white.opacity(0.35)
    static let redPanel = Color(red: 0.25, green: 0.0, blue: 0.0).opacity(0.5)

    /// Stroke width for panels and thin boxes.
    static let line: CGFloat = 1

    // Font sizes
    static let sizeTitle: CGFloat = 13
    static let sizeBody: CGFloat = 9.5
    static let sizeSmall: CGFloat = 8.5
    static let sizeTiny: CGFloat = 7

    static func font(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func text(_ string: String, size: CGFloat = HUDStyle.sizeBody, weight: Font.Weight = .medium, colour: Color = HUDStyle.fg) -> Text {
        Text(string).font(font(size, weight)).foregroundColor(colour)
    }

    static func signalColour(_ state: SignalState) -> Color {
        switch state {
        case .red: return red
        case .amber: return signalAmber
        case .green: return green
        case .unknown: return fgDim
        }
    }
}
