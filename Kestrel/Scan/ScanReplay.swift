import CoreVideo
import ImageIO
import Metal
import simd

struct ScanReplayFrame {
    let frame: ScanDepthFrame
    let pose: simd_float4x4
    let colour: Data?
}

enum ScanColourBuffer {
    static func make(from jpeg: Data) -> CVPixelBuffer? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let attributes: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                                         kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var created: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &created) == kCVReturnSuccess, let buffer = created else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }
}

extension ScanFusion {
    func replay(_ frames: [ScanReplayFrame], sensor: DepthSensor, mask: (simd_float4x4) -> ScanMask,
                progress: (Double) -> Void) -> Int {
        let setup = currentSetup
        release()
        guard begin(setup) else { return 0 }
        var integrated = 0
        for (index, entry) in frames.enumerated() {
            guard let metres = ScanDepthCodec.metres(entry.frame),
                  let depth = ScanDepthCodec.makeBuffer(metres: metres, width: entry.frame.width, height: entry.frame.height),
                  let commands = makeCommands() else { continue }
            let colour = entry.colour.flatMap { ScanColourBuffer.make(from: $0) }
            let input = ScanInput(depth: depth, colour: colour, intrinsics: entry.frame.intrinsics, geometryBasis: entry.frame.basis,
                                  imageBasis: entry.frame.imageBasis, minRange: sensor.minRangeMetres, maxRange: sensor.maxRangeMetres,
                                  displayMirrored: false, sequence: index + 1)
            if encode(input, guess: matrix_identity_float4x4, integrating: true, fillHoles: true, mask: mask(entry.pose),
                      seed: entry.pose, lockPose: true, into: commands) {
                integrated += 1
            }
            commands.commit()
            commands.waitUntilCompleted()
            progress(Double(index + 1) / Double(frames.count))
        }
        end()
        return integrated
    }
}
