import SwiftUI

/// Colours, fonts and shared sizes for the HUD: plain system type, thin rounded boxes, one accent for the target.
enum HUDStyle {
    /// Top bar and cards redraw at most 15 times a second. Only the box canvas runs at the camera rate.
    static let panelRefresh = 1.0 / 15

    // Colours
    static let fg = Color.white
    static let fgDim = Color.white.opacity(0.72)
    /// The locked target and the things that belong to it.
    static let accent = Color(red: 1.0, green: 0.8, blue: 0.0)
    /// Recording only.
    static let red = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let amber = Color(red: 1.0, green: 0.7, blue: 0.1)
    static let green = Color(red: 0.3, green: 0.85, blue: 0.4)

    // Boxes
    static let boxVehicle = Color.white.opacity(0.9)
    static let boxPerson = Color(red: 1.0, green: 0.92, blue: 0.55).opacity(0.9)
    static let boxSign = Color.white.opacity(0.8)
    static let boxObject = Color.white.opacity(0.5)
    static let boxPlate = Color.white.opacity(0.7)
    /// Fill behind box labels (Canvas has no material).
    static let pill = Color.black.opacity(0.45)

    /// Stroke width of a normal box and of the locked one.
    static let boxLine: CGFloat = 1.5
    static let lockLine: CGFloat = 2.5
    static let boxRadius: CGFloat = 6

    // Font sizes
    static let sizeLabel: CGFloat = 13
    static let sizeSecond: CGFloat = 12

    static func font(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }

    static func signalColour(_ state: SignalState) -> Color {
        switch state {
        case .red: return red
        case .amber: return amber
        case .green: return green
        case .unknown: return boxSign
        }
    }
}
