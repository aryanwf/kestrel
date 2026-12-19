import ARKit
import AVFoundation
import QuartzCore

final class ARSessionController: NSObject, @unchecked Sendable, ARSessionDelegate {
    let session = ARSession()

    var onFrame: ((CVPixelBuffer, Double) -> Void)?
    var onStatus: ((ARTrackingStatus) -> Void)?
    var onFieldOfView: ((Double) -> Void)?
    var onFPS: ((Double) -> Void)?
    var onInfo: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    var scene: ARScene?

    private let world: ARWorldState
    private let queue = DispatchQueue(label: "kestrel.ar.frames", qos: .userInteractive)
    private let converter = ARFrameConverter()
    private var convertCredit = 1.0
    private var formatFPS = 60.0
    private var reportedStatus: ARTrackingStatus?
    private var reportedFieldOfView = 0.0
    private var frameCount = 0
    private var windowStart = CACurrentMediaTime()

    init(world: ARWorldState) {
        self.world = world
        super.init()
        session.delegate = self
        session.delegateQueue = queue
    }

    func run(reset: Bool) {
        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = [.horizontal, .vertical]
        configuration.isAutoFocusEnabled = true
        configuration.isLightEstimationEnabled = false
        configuration.environmentTexturing = .none
        if let format = Self.preferredFormat() {
            configuration.videoFormat = format
            formatFPS = Double(format.framesPerSecond)
            let resolution = format.imageResolution
            onInfo?("\(Int(resolution.height))P\(format.framesPerSecond) AR")
        }
        reportedStatus = nil
        reportedFieldOfView = 0
        convertCredit = 1
        frameCount = 0
        windowStart = CACurrentMediaTime()
        session.run(configuration, options: reset ? [.resetTracking, .removeExistingAnchors] : [])
    }

    func pause() {
        session.pause()
    }

    private static func preferredFormat() -> ARConfiguration.VideoFormat? {
        let wanted = CameraLens.stored.deviceType
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        let lensMatches = formats.filter { $0.captureDeviceType == wanted }
        let pool = lensMatches.isEmpty ? formats.filter { $0.captureDeviceType == .builtInWideAngleCamera } : lensMatches
        func score(_ format: ARConfiguration.VideoFormat) -> Double {
            let size = format.imageResolution
            let area = Double(size.width * size.height)
            let distance = abs(area - 1920 * 1440) / (1920 * 1440)
            let fps = Double(format.framesPerSecond)
            return (fps >= 60 ? 10 : fps / 6) - distance * 4
        }
        return pool.max { score($0) < score($1) } ?? formats.first
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let received = CACurrentMediaTime()
        let orientation = world.orientation
        let pose = ARPose(frame: frame, orientation: orientation)
        world.push(pose, received: received)
        report(frame.camera.trackingState)
        reportFieldOfView(frame)
        countFrame(received)
        if let scene, world.effects.dustMap, let cloud = frame.rawFeaturePoints {
            scene.dust.ingest(cloud, now: received)
        }

        let cameraFPS = Double(PerfProfile.current.cameraFPS)
        convertCredit = min(convertCredit + min(cameraFPS, formatFPS) / formatFPS, 2)
        guard convertCredit >= 1 else { return }
        convertCredit -= 1
        guard let buffer = converter.convert(frame.capturedImage, orientation: orientation) else { return }
        MotionService.shared.setCaptureAngle(orientation.captureAngle)
        let stamp = abs(received - frame.timestamp) < 1 ? frame.timestamp : received
        onFrame?(buffer, stamp)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let code = (error as NSError).code
        if code == ARError.Code.cameraUnauthorized.rawValue {
            onFailure?("Camera access denied. Enable it in Settings.")
        } else {
            onFailure?("AR could not start")
        }
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        scene?.planes.add(anchors, now: CACurrentMediaTime())
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        scene?.planes.update(anchors, now: CACurrentMediaTime())
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        scene?.planes.remove(anchors)
    }

    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool {
        true
    }

    private func report(_ state: ARCamera.TrackingState) {
        let status = ARTrackingStatus(state)
        world.setStatus(status)
        guard status != reportedStatus else { return }
        reportedStatus = status
        onStatus?(status)
    }

    private func reportFieldOfView(_ frame: ARFrame) {
        let size = frame.camera.imageResolution
        let focal = Double(frame.camera.intrinsics[0][0])
        guard focal > 1 else { return }
        let degrees = 2 * atan(Double(max(size.width, size.height)) / 2 / focal) * 180 / .pi
        guard abs(degrees - reportedFieldOfView) > 0.05 else { return }
        reportedFieldOfView = degrees
        onFieldOfView?(degrees)
    }

    private func countFrame(_ now: Double) {
        frameCount += 1
        guard now - windowStart >= 1 else { return }
        onFPS?(Double(frameCount) / (now - windowStart))
        frameCount = 0
        windowStart = now
    }
}
