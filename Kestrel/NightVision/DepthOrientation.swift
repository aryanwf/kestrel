import Foundation
import simd

struct DepthOrientation: Equatable {
    let quarterTurns: Int
    let mirrored: Bool

    init(quarterTurns: Int, mirrored: Bool) {
        self.quarterTurns = ((quarterTurns % 4) + 4) % 4
        self.mirrored = mirrored
    }

    static func automatic(position: CameraPosition, mirrorFront: Bool) -> DepthOrientation {
        DepthOrientation(quarterTurns: 1, mirrored: position == .front && mirrorFront)
    }

    static func videoFrame(position: CameraPosition) -> DepthOrientation {
        DepthOrientation(quarterTurns: 1, mirrored: position == .front)
    }

    func adjusted(extraTurns: Int, flipped: Bool) -> DepthOrientation {
        DepthOrientation(quarterTurns: quarterTurns + extraTurns, mirrored: mirrored != flipped)
    }

    var basis: SIMD4<Float> {
        var matrix: SIMD4<Float>
        switch quarterTurns {
        case 1: matrix = SIMD4(0, -1, 1, 0)
        case 2: matrix = SIMD4(-1, 0, 0, -1)
        case 3: matrix = SIMD4(0, 1, -1, 0)
        default: matrix = SIMD4(1, 0, 0, 1)
        }
        if mirrored {
            matrix.x = -matrix.x
            matrix.y = -matrix.y
        }
        return matrix
    }

    func map(_ point: SIMD2<Float>) -> SIMD2<Float> {
        let m = basis
        return SIMD2(m.x * point.x + m.y * point.y, m.z * point.x + m.w * point.y)
    }

    func mapNormalised(_ point: SIMD2<Float>) -> SIMD2<Float> {
        map(point - SIMD2(0.5, 0.5)) + SIMD2(0.5, 0.5)
    }

    func mapNormalisedRect(_ rect: SIMD4<Float>) -> SIMD4<Float> {
        let a = mapNormalised(SIMD2(rect.x, rect.y))
        let b = mapNormalised(SIMD2(rect.z, rect.w))
        return SIMD4(min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y))
    }
}

enum NightVisionDiagnostics {
    private static let lock = NSLock()
    private static var current = ""

    static var line: String {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    static func publish(position: CameraPosition, shown: DepthOrientation, automatic: DepthOrientation,
                        connectionAngle: Double, width: Int, height: Int) {
        let text = "NV \(position.rawValue) rot \(shown.quarterTurns * 90) mir \(shown.mirrored ? 1 : 0) "
            + "auto \(automatic.quarterTurns * 90) conn \(Int(connectionAngle.rounded())) depth \(width)x\(height)"
        lock.lock()
        current = text
        lock.unlock()
    }
}
