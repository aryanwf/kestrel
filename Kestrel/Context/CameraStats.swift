import AVFoundation

/// Live exposure / lens readout sampled from the capture device a few times per second.
struct CameraStats: Equatable {
    var iso: Float = 0
    /// Seconds.
    var exposureSeconds: Double = 0
    /// Nil when the white balance gains are not valid yet.
    var whiteBalanceKelvin: Int?
    /// 0 (near) ... 1 (far).
    var lensPosition: Float = 0
    /// Horizontal field of view in degrees.
    var fieldOfView: Float = 0
    var width: Int = 0
    var height: Int = 0
    var fps: Int = 0
    var ultraWide = false

    static func sample(_ device: AVCaptureDevice) -> CameraStats {
        var stats = CameraStats()
        stats.ultraWide = device.deviceType == .builtInUltraWideCamera
        stats.iso = device.iso
        stats.exposureSeconds = CMTimeGetSeconds(device.exposureDuration)
        stats.lensPosition = device.lensPosition
        stats.fieldOfView = device.activeFormat.videoFieldOfView
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        stats.width = Int(dims.width)
        stats.height = Int(dims.height)
        let frame = CMTimeGetSeconds(device.activeVideoMinFrameDuration)
        if frame > 0 { stats.fps = Int((1 / frame).rounded()) }

        // temperatureAndTintValues raises an exception if any gain is outside 1...maxWhiteBalanceGain.
        let raw = device.deviceWhiteBalanceGains
        let maxGain = device.maxWhiteBalanceGain
        func clamp(_ v: Float) -> Float { min(max(v, 1), maxGain) }
        if raw.redGain.isFinite, raw.greenGain.isFinite, raw.blueGain.isFinite {
            let gains = AVCaptureDevice.WhiteBalanceGains(
                redGain: clamp(raw.redGain), greenGain: clamp(raw.greenGain), blueGain: clamp(raw.blueGain))
            let values = device.temperatureAndTintValues(for: gains)
            stats.whiteBalanceKelvin = Int(values.temperature.rounded())
        }
        return stats
    }

    /// `LENS 0.5X` or `LENS 1X`.
    var lensLabel: String { ultraWide ? "LENS 0.5X" : "LENS 1X" }

    /// Resolution label such as "1080P60".
    var formatLabel: String {
        guard height > 0 else { return "" }
        return fps > 0 ? "\(height)P\(fps)" : "\(height)P"
    }

    /// "1/60S" style shutter text.
    var shutterLabel: String {
        guard exposureSeconds > 0 else { return "--" }
        if exposureSeconds >= 0.5 { return String(format: "%.1fS", exposureSeconds) }
        return "1/\(Int((1 / exposureSeconds).rounded()))S"
    }
}
