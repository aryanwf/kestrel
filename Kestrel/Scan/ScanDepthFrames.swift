import CoreVideo
import Foundation
import simd

struct ScanDepthFrame {
    var serial: Int
    var cameraToVolume: simd_float4x4
    var intrinsics: SIMD4<Float>
    var basis: SIMD4<Float>
    var imageBasis: SIMD4<Float>
    var width: Int
    var height: Int
    var depth: Data
}

struct ScanDepthCloud {
    let width: Int
    let height: Int
    let intrinsics: SIMD4<Float>
    let basis: SIMD4<Float>
    var vertices: [SIMD3<Float>]
    var normals: [SIMD3<Float>]
}

enum ScanDepthCodec {
    private static let unitsPerMetre: Float = 4000
    private static let blockSize = 4

    static func compress(_ buffer: CVPixelBuffer) -> (data: Data, width: Int, height: Int)? {
        let type = CVPixelBufferGetPixelFormatType(buffer)
        guard type == kCVPixelFormatType_DepthFloat16 || type == kCVPixelFormatType_DepthFloat32 else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var values = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes)
            for x in 0..<width {
                let metres: Float = type == kCVPixelFormatType_DepthFloat16
                    ? Float(row.load(fromByteOffset: x * 2, as: Float16.self))
                    : row.load(fromByteOffset: x * 4, as: Float.self)
                if metres.isFinite, metres > 0 { values[y * width + x] = UInt16(min(65535, (metres * unitsPerMetre).rounded())) }
            }
        }
        let raw = values.withUnsafeBytes { Data($0) }
        guard let packed = try? (raw as NSData).compressed(using: .zlib) as Data else { return nil }
        return (packed, width, height)
    }

    static func metres(_ frame: ScanDepthFrame) -> [Float]? {
        guard let raw = try? (frame.depth as NSData).decompressed(using: .zlib) as Data,
              raw.count >= frame.width * frame.height * 2 else { return nil }
        var values = [Float](repeating: 0, count: frame.width * frame.height)
        raw.withUnsafeBytes { bytes in
            for i in 0..<values.count {
                values[i] = Float(bytes.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self)) / unitsPerMetre
            }
        }
        return values
    }

    static func cloud(_ frame: ScanDepthFrame) -> ScanDepthCloud? {
        guard let depth = metres(frame) else { return nil }
        let step = blockSize
        let width = frame.width / step
        let height = frame.height / step
        guard width > 8, height > 8 else { return nil }
        let intrinsics = frame.intrinsics * (1 / Float(step))
        let basis = frame.basis
        var vertices = [SIMD3<Float>](repeating: .zero, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                var reference: Float = 0
                var sum: Float = 0
                var count: Float = 0
                for dy in 0..<step {
                    for dx in 0..<step {
                        let d = depth[(y * step + dy) * frame.width + x * step + dx]
                        guard d > 0 else { continue }
                        if reference == 0 { reference = d }
                        if abs(d - reference) < 0.02 + 0.03 * reference {
                            sum += d
                            count += 1
                        }
                    }
                }
                guard count >= 4 else { continue }
                let d = sum / count
                let px = (Float(x) + 0.5 - intrinsics.z) / intrinsics.x * d
                let py = (Float(y) + 0.5 - intrinsics.w) / intrinsics.y * d
                vertices[y * width + x] = SIMD3(basis.x * px + basis.y * py, basis.z * px + basis.w * py, d)
            }
        }
        var normals = [SIMD3<Float>](repeating: .zero, count: width * height)
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let centre = vertices[y * width + x]
                let left = vertices[y * width + x - 1]
                let right = vertices[y * width + x + 1]
                let above = vertices[(y - 1) * width + x]
                let below = vertices[(y + 1) * width + x]
                guard centre.z > 0, left.z > 0, right.z > 0, above.z > 0, below.z > 0 else { continue }
                let limit = 0.03 + 0.05 * centre.z
                guard abs(right.z - left.z) < limit, abs(below.z - above.z) < limit else { continue }
                var normal = simd_cross(right - left, below - above)
                let length = simd_length(normal)
                guard length > 1e-9 else { continue }
                normal /= length
                if simd_dot(normal, centre) > 0 { normal = -normal }
                normals[y * width + x] = normal
            }
        }
        return ScanDepthCloud(width: width, height: height, intrinsics: intrinsics, basis: basis, vertices: vertices, normals: normals)
    }

    static func makeBuffer(metres: [Float], width: Int, height: Int) -> CVPixelBuffer? {
        var created: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_DepthFloat32, attributes as CFDictionary, &created) == kCVReturnSuccess,
              let buffer = created else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
            for x in 0..<width { row[x] = metres[y * width + x] }
        }
        return buffer
    }
}
