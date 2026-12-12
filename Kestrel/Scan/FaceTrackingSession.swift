import ARKit
import AVFoundation
import QuartzCore
import simd

final class FaceTrackingSession: NSObject, ARSessionDelegate {
    static var isSupported: Bool { ARFaceTrackingConfiguration.isSupported }

    private static let exposureLockDelay = 1.2
    private static let poseCheckInterval = 30

    var onFrame: ((DepthFrame) -> Void)?
    var onFaceVisible: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?

    private let session = ARSession()
    private let queue = DispatchQueue(label: "kestrel.scan.face", qos: .userInteractive)
    private let converter = ARFrameConverter()
    private var lastDepthStamp = -1.0
    private var faceVisible: Bool?
    private var depthFrameCount = 0
    private var running = false
    private var lockedDevice: AVCaptureDevice?
    private var lockWork: DispatchWorkItem?

    override init() {
        super.init()
        session.delegate = self
        session.delegateQueue = queue
    }

    func start() {
        let configuration = ARFaceTrackingConfiguration()
        configuration.maximumNumberOfTrackedFaces = 1
        configuration.isLightEstimationEnabled = false
        configuration.isAutoFocusEnabled = true
        if let format = Self.preferredFormat() {
            configuration.videoFormat = format
            let size = format.imageResolution
            ScanLog.shared.add("face format \(Int(size.width))x\(Int(size.height)) \(format.framesPerSecond)fps")
        }
        lastDepthStamp = -1
        faceVisible = nil
        depthFrameCount = 0
        running = true
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        let work = DispatchWorkItem { [weak self] in self?.lockExposure() }
        lockWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.exposureLockDelay, execute: work)
    }

    func stop() {
        guard running else { return }
        running = false
        lockWork?.cancel()
        lockWork = nil
        unlockExposure()
        session.pause()
    }

    private static func preferredFormat() -> ARConfiguration.VideoFormat? {
        let formats = ARFaceTrackingConfiguration.supportedVideoFormats
        let fourByThree = formats.filter {
            $0.imageResolution.height > 0 && abs($0.imageResolution.width / $0.imageResolution.height - 4.0 / 3.0) < 0.02
        }
        let aligned = fourByThree.isEmpty ? formats : fourByThree
        let smooth = aligned.filter { $0.framesPerSecond >= 30 }
        let pool = smooth.isEmpty ? aligned : smooth
        return pool.max { lhs, rhs in
            let left = lhs.imageResolution.width * lhs.imageResolution.height
            let right = rhs.imageResolution.width * rhs.imageResolution.height
            return left != right ? left < right : lhs.framesPerSecond < rhs.framesPerSecond
        }
    }

    private func lockExposure() {
        guard running, let device = ARFaceTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera else {
            ScanLog.shared.add("exposure lock unavailable")
            return
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
            if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            lockedDevice = device
            ScanLog.shared.add("exposure and white balance locked")
        } catch {
            ScanLog.shared.add("exposure lock failed")
        }
    }

    private func unlockExposure() {
        guard let device = lockedDevice else { return }
        lockedDevice = nil
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        } catch {
            ScanLog.shared.add("exposure unlock failed")
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let anchor = frame.anchors.compactMap { $0 as? ARFaceAnchor }.first
        let tracked = anchor?.isTracked ?? false
        if faceVisible != tracked {
            faceVisible = tracked
            onFaceVisible?(tracked)
        }
        guard let depthData = frame.capturedDepthData, frame.capturedDepthDataTimestamp != lastDepthStamp else { return }
        lastDepthStamp = frame.capturedDepthDataTimestamp
        deliver(frame, depthData: depthData, anchor: anchor, tracked: tracked)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let code = (error as NSError).code
        ScanLog.shared.add("face session failed code \(code)")
        onFailure?(code == ARError.Code.cameraUnauthorized.rawValue ? "Camera access denied. Enable it in Settings." : "Face tracking could not start")
    }

    private func deliver(_ frame: ARFrame, depthData: AVDepthData, anchor: ARFaceAnchor?, tracked: Bool) {
        var depth = depthData
        let type = depth.depthDataType
        if type != kCVPixelFormatType_DepthFloat16 && type != kCVPixelFormatType_DepthFloat32 {
            depth = depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat16)
        }
        let map = depth.depthDataMap
        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        let image = frame.camera.imageResolution
        guard image.width > 0, image.height > 0 else { return }
        let k = frame.camera.intrinsics
        let scaleX = Float(width) / Float(image.width)
        let scaleY = Float(height) / Float(image.height)
        let intrinsics = SIMD4<Float>(k.columns.0.x * scaleX, k.columns.1.y * scaleY, k.columns.2.x * scaleX, k.columns.2.y * scaleY)

        let shown = NightVisionSettings.orientation(for: .front)
        let basis = DepthOrientation(quarterTurns: shown.quarterTurns, mirrored: false).basis
        var head = HeadPose(tracked: false, headToCamera: matrix_identity_float4x4)
        if let anchor, tracked {
            let vision = HeadFrame.headToVision(head: anchor.transform, camera: frame.camera.transform)
            head = HeadPose(tracked: true, headToCamera: HeadFrame.headToCamera(vision: vision, basis: basis))
            depthFrameCount += 1
            if depthFrameCount % Self.poseCheckInterval == 1 { logPoseCheck(vision: vision, map: map, intrinsics: intrinsics) }
        }

        let colour = converter.convert(frame.capturedImage, orientation: .landscapeRight)
        onFrame?(DepthFrame(buffer: map, intrinsics: intrinsics, orientation: shown,
                            imageOrientation: DepthOrientation(quarterTurns: 0, mirrored: false),
                            sensor: .trueDepth, time: CACurrentMediaTime(), colour: colour, head: head))
    }

    private func logPoseCheck(vision: simd_float4x4, map: CVPixelBuffer, intrinsics: SIMD4<Float>) {
        let origin = vision.columns.3
        guard origin.z > 0.05 else { return }
        let x = Int((intrinsics.x * origin.x / origin.z + intrinsics.z).rounded())
        let y = Int((intrinsics.y * origin.y / origin.z + intrinsics.w).rounded())
        guard let measured = Self.depth(map, x: x, y: y) else {
            ScanLog.shared.add(String(format: "pose check origin %.3f m projects outside depth at %d,%d", origin.z, x, y))
            return
        }
        ScanLog.shared.add(String(format: "pose check origin %.3f m surface %.3f m gap %.3f m", origin.z, measured, origin.z - measured))
    }

    private static func depth(_ map: CVPixelBuffer, x: Int, y: Int) -> Float? {
        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(map))
        let value: Float
        if CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat16 {
            value = Float(row.load(fromByteOffset: x * 2, as: Float16.self))
        } else {
            value = row.load(fromByteOffset: x * 4, as: Float.self)
        }
        return value.isFinite && value > 0 ? value : nil
    }
}
