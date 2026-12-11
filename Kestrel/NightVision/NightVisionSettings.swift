import AVFoundation
import Metal
import simd

enum NightVisionKey {
    static let cameraPosition = "cameraPosition"
    static let nightVision = "nightVision"
    static let nightDensity = "nightDensity"
    static let nightPalette = "nightPalette"
    static let nightAutoSuggest = "nightAutoSuggest"
}

enum NightDensity: String, CaseIterable {
    case low
    case medium
    case high

    var title: String { rawValue.capitalized }

    var grid: (width: Int, height: Int) {
        switch self {
        case .low: return (160, 120)
        case .medium: return (230, 172)
        case .high: return (280, 210)
        }
    }

    var reduced: NightDensity {
        switch self {
        case .high: return .medium
        case .medium, .low: return .low
        }
    }
}

enum NightPalette: String, CaseIterable {
    case aurora
    case ember
    case frost

    var title: String { rawValue.capitalized }

    var stops: [SIMD4<Float>] {
        switch self {
        case .aurora:
            return [SIMD4(1.00, 0.96, 0.86, 1), SIMD4(0.30, 0.88, 1.00, 1),
                    SIMD4(0.16, 0.34, 0.95, 1), SIMD4(0.50, 0.22, 0.90, 1)]
        case .ember:
            return [SIMD4(1.00, 0.95, 0.78, 1), SIMD4(1.00, 0.62, 0.22, 1),
                    SIMD4(0.86, 0.20, 0.42, 1), SIMD4(0.32, 0.12, 0.60, 1)]
        case .frost:
            return [SIMD4(1.00, 1.00, 1.00, 1), SIMD4(0.74, 0.90, 1.00, 1),
                    SIMD4(0.44, 0.60, 0.86, 1), SIMD4(0.24, 0.30, 0.58, 1)]
        }
    }
}

enum NightVisionSettings {
    private static var defaults: UserDefaults { .standard }

    static var enabled: Bool {
        get { defaults.bool(forKey: NightVisionKey.nightVision) }
        set { defaults.set(newValue, forKey: NightVisionKey.nightVision) }
    }

    static var density: NightDensity {
        NightDensity(rawValue: defaults.string(forKey: NightVisionKey.nightDensity) ?? "") ?? .medium
    }

    static var palette: NightPalette {
        NightPalette(rawValue: defaults.string(forKey: NightVisionKey.nightPalette) ?? "") ?? .aurora
    }

    static var autoSuggest: Bool {
        defaults.object(forKey: NightVisionKey.nightAutoSuggest) == nil ? true : defaults.bool(forKey: NightVisionKey.nightAutoSuggest)
    }
}

enum NightVisionSupport {
    static let isAvailable: Bool = {
        AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil && MTLCreateSystemDefaultDevice() != nil
    }()

    static let usefulRangeMetres: Float = 3
    static let maxRangeMetres: Float = 4
    static let minRangeMetres: Float = 0.15
}

struct DepthFrame {
    let buffer: CVPixelBuffer
    let intrinsics: SIMD4<Float>
    let quarterTurns: Int
    let mirrored: Bool
    let time: Double

    var basis: SIMD4<Float> {
        var m: SIMD4<Float>
        switch quarterTurns {
        case 1: m = SIMD4(0, -1, 1, 0)
        case 2: m = SIMD4(-1, 0, 0, -1)
        case 3: m = SIMD4(0, 1, -1, 0)
        default: m = SIMD4(1, 0, 0, 1)
        }
        if mirrored {
            m.x = -m.x
            m.y = -m.y
        }
        return m
    }
}

enum AmbientLight {
    static func measure(_ buffer: CVPixelBuffer) -> Float? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let columns = 24
        let rows = 16
        var total = 0
        for row in 0..<rows {
            let y = (row * 2 + 1) * height / (rows * 2)
            let line = base.advanced(by: y * rowBytes)
            for column in 0..<columns {
                let x = (column * 2 + 1) * width / (columns * 2)
                let pixel = line.advanced(by: x * 4).assumingMemoryBound(to: UInt8.self)
                total += Int(pixel[0]) * 29 + Int(pixel[1]) * 150 + Int(pixel[2]) * 77
            }
        }
        return Float(total) / Float(columns * rows * 256 * 255)
    }
}
