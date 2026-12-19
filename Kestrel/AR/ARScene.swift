import Metal
import simd

struct ARUniforms {
    var viewProjection = matrix_identity_float4x4
    var camera = SIMD4<Float>(0, 0, 0, 0)
    var view = SIMD4<Float>(1, 1, 1, 1)
    var range = SIMD4<Float>(0.4, 6, 2.4, 0)
    var pulse = SIMD4<Float>(0, 0, 0, -100)
    var pulseShape = SIMD4<Float>(0.8, 0, 0, 0)
    var palette0 = SIMD4<Float>(0, 0, 0, 1)
    var palette1 = SIMD4<Float>(0, 0, 0, 1)
    var palette2 = SIMD4<Float>(0, 0, 0, 1)
    var palette3 = SIMD4<Float>(0, 0, 0, 1)
}

struct ARPlaneUniforms {
    var model = matrix_identity_float4x4
    var info = SIMD4<Float>(0, 0, 0, 0)
}

enum AREffectFlag {
    static let planeDots: Float = 1
    static let grid: Float = 2
    static let decimate: Float = 4
}

final class ARScene: @unchecked Sendable {
    let device: MTLDevice
    let dust: ARDustMap
    let planes: ARPlaneStore

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let dust = ARDustMap(device: device),
              let planes = ARPlaneStore(device: device, epoch: dust.epoch) else { return nil }
        self.device = device
        self.dust = dust
        self.planes = planes
    }

    func reset() {
        dust.reset()
        planes.reset()
    }
}
