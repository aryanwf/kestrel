import Foundation
import simd

struct DepthOrientation: Equatable {
    let quarterTurns: Int
    let mirrored: Bool

    static let portrait = DepthOrientation(quarterTurns: 1, mirrored: false)

    init(quarterTurns: Int, mirrored: Bool) {
        self.quarterTurns = ((quarterTurns % 4) + 4) % 4
        self.mirrored = mirrored
    }

    init(rotationAngle: Double, mirrored: Bool) {
        self.init(quarterTurns: Int((rotationAngle / 90).rounded()), mirrored: mirrored)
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

    static func tilt(roll: Float, pitch: Float, quarterTurns: Int) -> SIMD2<Float> {
        switch ((quarterTurns % 4) + 4) % 4 {
        case 0: return SIMD2(pitch, -roll)
        case 2: return SIMD2(-pitch, roll)
        case 3: return SIMD2(-roll, -pitch)
        default: return SIMD2(roll, pitch)
        }
    }
}
