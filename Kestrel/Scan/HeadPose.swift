import simd

struct HeadPose {
    var tracked: Bool
    var headToCamera: simd_float4x4

    var originDepth: Float { headToCamera.columns.3.z }
}

enum HeadFrame {
    private static let openGLToVision = simd_float4x4(diagonal: SIMD4(1, -1, -1, 1))

    static func headToVision(head: simd_float4x4, camera: simd_float4x4) -> simd_float4x4 {
        openGLToVision * camera.inverse * head
    }

    static func headToCamera(vision: simd_float4x4, basis: SIMD4<Float>) -> simd_float4x4 {
        rotation(of: basis) * vision
    }

    private static func rotation(of basis: SIMD4<Float>) -> simd_float4x4 {
        simd_float4x4(columns: (SIMD4(basis.x, basis.z, 0, 0), SIMD4(basis.y, basis.w, 0, 0),
                                SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)))
    }
}
