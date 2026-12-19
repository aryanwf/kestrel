import AVFoundation
import Metal
import simd

enum NightVisionKey {
    static let cameraPosition = SettingKey("cameraPosition", default: CameraPosition.back)
    static let nightVision = SettingKey("nightVision", default: false)
    static let nightDensity = SettingKey("nightDensity", default: NightDensity.medium)
    static let nightPalette = SettingKey("nightPalette", default: NightPalette.aurora)
    static let nightStyle = SettingKey("nightStyle", default: NightStyle.clean)
    static let nightMirrorFront = SettingKey("nightMirrorFront", default: true)
    static let nightAutoSuggest = SettingKey("nightAutoSuggest", default: true)
    static let nightStabilised = SettingKey("nightStabilised", default: false)
    static let failedSensors = SettingKey<String>("nightVisionFailedSensors", default: "")

    static func extraRotation(_ position: CameraPosition) -> SettingKey<Int> {
        SettingKey("nightExtraRotation_\(position.rawValue)", default: 0) { (($0 % 4) + 4) % 4 }
    }

    static func extraFlip(_ position: CameraPosition) -> SettingKey<Bool> {
        SettingKey("nightExtraFlip_\(position.rawValue)", default: false)
    }
}

extension CameraPosition: SettingValue {}
extension NightDensity: SettingValue {}
extension NightPalette: SettingValue {}
extension NightStyle: SettingValue {}

enum NightStyle: String, CaseIterable {
    case clean
    case dust

    var title: String { self == .clean ? "Clean dots" : "Magic dust" }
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

    var dotStride: Int {
        switch self {
        case .low: return 3
        case .medium: return 2
        case .high: return 1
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
    private static var store: SettingsStore { .standard }

    static var enabled: Bool {
        get { store[NightVisionKey.nightVision] }
        set { store[NightVisionKey.nightVision] = newValue }
    }

    static var density: NightDensity { store[NightVisionKey.nightDensity] }
    static var mirrorFront: Bool { store[NightVisionKey.nightMirrorFront] }

    static func extraTurns(for position: CameraPosition) -> Int {
        store[NightVisionKey.extraRotation(position)]
    }

    static func extraFlip(for position: CameraPosition) -> Bool {
        store[NightVisionKey.extraFlip(position)]
    }

    static func rotateOneTurn(for position: CameraPosition) {
        store[NightVisionKey.extraRotation(position)] = (extraTurns(for: position) + 1) % 4
    }

    static func resetOrientation(for position: CameraPosition) {
        store.reset(NightVisionKey.extraRotation(position))
        store.reset(NightVisionKey.extraFlip(position))
    }

    static func automaticOrientation(for position: CameraPosition) -> DepthOrientation {
        DepthOrientation.automatic(position: position, mirrorFront: mirrorFront)
    }

    static func orientation(for position: CameraPosition) -> DepthOrientation {
        automaticOrientation(for: position)
            .adjusted(extraTurns: extraTurns(for: position), flipped: extraFlip(for: position))
    }

    static var style: NightStyle { store[NightVisionKey.nightStyle] }
    static var palette: NightPalette { store[NightVisionKey.nightPalette] }

    static var stabilised: Bool {
        get { store[NightVisionKey.nightStabilised] }
        set { store[NightVisionKey.nightStabilised] = newValue }
    }

    static var autoSuggest: Bool { store[NightVisionKey.nightAutoSuggest] }
}

enum DepthSensor: String, CaseIterable {
    case trueDepth
    case lidar

    init(position: CameraPosition) {
        self = position == .front ? .trueDepth : .lidar
    }

    var title: String { self == .lidar ? "LiDAR" : "TrueDepth" }

    var isPresent: Bool {
        switch self {
        case .trueDepth:
            return AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
        case .lidar:
            return AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) != nil
        }
    }

    var minRangeMetres: Float { self == .lidar ? 0.3 : 0.15 }
    var maxRangeMetres: Float { self == .lidar ? 5 : 4 }
    var usefulRangeMetres: Float { self == .lidar ? 5 : 3 }
    var colourRangeMetres: SIMD2<Float> { self == .lidar ? SIMD2(0.4, 4.5) : SIMD2(0.25, 3) }

    var coveredHint: String {
        self == .lidar
            ? "Make sure the rear camera is not covered or in use by another app"
            : "Make sure the front camera is not covered or in use by another app"
    }
}

enum NightVisionSupport {
    static let installed: [DepthSensor] = {
        guard MTLCreateSystemDefaultDevice() != nil else { return [] }
        return DepthSensor.allCases.filter { $0.isPresent }
    }()

    static var isAvailable: Bool { !installed.isEmpty }

    static var storedFailures: String {
        SettingsStore.standard[NightVisionKey.failedSensors]
    }

    static func isAvailable(at position: CameraPosition, failures: String = storedFailures) -> Bool {
        let sensor = DepthSensor(position: position)
        return installed.contains(sensor) && !failures.contains(sensor.rawValue)
    }

    static func markFailed(_ sensor: DepthSensor) {
        let failures = storedFailures
        guard !failures.contains(sensor.rawValue) else { return }
        SettingsStore.standard[NightVisionKey.failedSensors] = failures + sensor.rawValue + ","
        NightVisionSettings.enabled = false
    }

    static func clearFailures() {
        SettingsStore.standard.reset(NightVisionKey.failedSensors)
    }

    static var detectedDescription: String {
        let found = DepthSensor.allCases.filter { $0.isPresent }.map { $0.title }
        return found.isEmpty ? "None" : found.joined(separator: ", ")
    }

    static var hardwareIdentifier: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

struct DepthFrame {
    let buffer: CVPixelBuffer
    let intrinsics: SIMD4<Float>
    let orientation: DepthOrientation
    let imageOrientation: DepthOrientation
    let sensor: DepthSensor
    let time: Double
    var colour: CVPixelBuffer?
    var head: HeadPose?

    var basis: SIMD4<Float> { orientation.basis }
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
