import SwiftUI

extension HUDStyle {

    static let lock = Color(red: 1.0, green: 0.8, blue: 0.4)
    static let lockCore = Color(red: 1.0, green: 0.93, blue: 0.75)
}

enum HUDFamily {
    case vehicle
    case person
    case twoWheeler
    case other

    init(_ track: Track) {
        switch track.category {
        case .veh: self = track.label == "MOTO" ? .twoWheeler : .vehicle
        case .ped: self = .person
        case .cyc: self = .twoWheeler
        default: self = .other
        }
    }

    var colour: Color {
        switch self {
        case .vehicle: return Color(red: 0.55, green: 0.84, blue: 1.0)
        case .person: return Color(red: 0.60, green: 0.96, blue: 0.80)
        case .twoWheeler: return Color(red: 0.76, green: 0.70, blue: 1.0)
        case .other: return Color(red: 0.86, green: 0.89, blue: 0.94)
        }
    }
}

enum TargetFrame {

    static func armLength(_ rect: CGRect) -> CGFloat {
        min(max(min(rect.width, rect.height) * 0.24, 7), 28)
    }

    static func brackets(_ rect: CGRect, arm: CGFloat, radius: CGFloat) -> Path {
        var path = Path()
        guard arm >= 1 else { return path }
        let r = min(radius, arm * 0.7)
        let minX = rect.minX, minY = rect.minY, maxX = rect.maxX, maxY = rect.maxY

        path.move(to: CGPoint(x: minX, y: minY + arm))
        path.addLine(to: CGPoint(x: minX, y: minY + r))
        path.addQuadCurve(to: CGPoint(x: minX + r, y: minY), control: CGPoint(x: minX, y: minY))
        path.addLine(to: CGPoint(x: minX + arm, y: minY))

        path.move(to: CGPoint(x: maxX - arm, y: minY))
        path.addLine(to: CGPoint(x: maxX - r, y: minY))
        path.addQuadCurve(to: CGPoint(x: maxX, y: minY + r), control: CGPoint(x: maxX, y: minY))
        path.addLine(to: CGPoint(x: maxX, y: minY + arm))

        path.move(to: CGPoint(x: maxX, y: maxY - arm))
        path.addLine(to: CGPoint(x: maxX, y: maxY - r))
        path.addQuadCurve(to: CGPoint(x: maxX - r, y: maxY), control: CGPoint(x: maxX, y: maxY))
        path.addLine(to: CGPoint(x: maxX - arm, y: maxY))

        path.move(to: CGPoint(x: minX + arm, y: maxY))
        path.addLine(to: CGPoint(x: minX + r, y: maxY))
        path.addQuadCurve(to: CGPoint(x: minX, y: maxY - r), control: CGPoint(x: minX, y: maxY))
        path.addLine(to: CGPoint(x: minX, y: maxY - arm))
        return path
    }

    static func sideTicks(_ rect: CGRect, length: CGFloat, gap: CGFloat) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY - gap))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.minY - gap - length))
        path.move(to: CGPoint(x: rect.midX, y: rect.maxY + gap))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY + gap + length))
        path.move(to: CGPoint(x: rect.minX - gap, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX - gap - length, y: rect.midY))
        path.move(to: CGPoint(x: rect.maxX + gap, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX + gap + length, y: rect.midY))
        return path
    }

    static func scaled(_ rect: CGRect, _ k: CGFloat) -> CGRect {
        CGRect(x: rect.midX - rect.width * k / 2, y: rect.midY - rect.height * k / 2, width: rect.width * k, height: rect.height * k)
    }
}
