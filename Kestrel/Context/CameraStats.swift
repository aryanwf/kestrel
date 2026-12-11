import AVFoundation

struct CameraStats: Equatable {
    var iso: Float = 0

    var exposureSeconds: Double = 0

    var whiteBalanceKelvin: Int?

    var lensPosition: Float = 0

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
}
