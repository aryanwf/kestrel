import AVFoundation
import UIKit

/// Back wide camera, 1080p, 60 fps when the device offers it (30 otherwise), BGRA frames.
final class CameraService: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()

    /// Called on the frame queue for every frame. Buffers are upright (rotated by the output connection).
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onFPS: ((Double) -> Void)?
    var onInfo: ((String) -> Void)?
    var onError: ((String) -> Void)?
    /// Called on a utility queue about 4 times per second.
    var onStats: ((CameraStats) -> Void)?
    private let statsQueue = DispatchQueue(label: "kestrel.camera.stats", qos: .utility)
    private var statsTimer: DispatchSourceTimer?
    /// Horizontal field of view (degrees) of the active format, called once after configuration.
    var onFieldOfView: ((Double) -> Void)?

    private let sessionQueue = DispatchQueue(label: "kestrel.camera.session")
    private let frameQueue = DispatchQueue(label: "kestrel.camera.frames", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private var configured = false

    // Main thread only.
    private var device: AVCaptureDevice?
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    // Frame queue only.
    private var frameCount = 0
    private var windowStart = CACurrentMediaTime()

    // MARK: Lifecycle

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    self?.run()
                } else {
                    self?.onError?("CAMERA ACCESS DENIED")
                }
            }
        default:
            onError?("CAMERA ACCESS DENIED. ENABLE IT IN SETTINGS.")
        }
    }

    func stop() {
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func run() {
        sessionQueue.async { [self] in
            if !configured {
                guard configure() else { return }
                configured = true
            }
            if !session.isRunning { session.startRunning() }
        }
    }

    // MARK: Configuration (session queue)

    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            onError?("NO BACK CAMERA AVAILABLE")
            return false
        }

        session.beginConfiguration()
        session.sessionPreset = .hd1920x1080
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            onError?("CANNOT ADD CAMERA INPUT")
            return false
        }
        session.addInput(input)

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            onError?("CANNOT ADD VIDEO OUTPUT")
            return false
        }
        session.addOutput(output)
        session.commitConfiguration()

        let fps = selectFormat(device)

        if let connection = output.connection(with: .video),
           connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }

        onFieldOfView?(Double(device.activeFormat.videoFieldOfView))
        onInfo?("1080P\(fps)")
        startStatsTimer(device)
        DispatchQueue.main.async { [self] in
            self.device = device
            setupRotationIfReady()
        }
        return true
    }

    /// Picks a 1080p format at 60 fps if available, else 30. Returns the fps used.
    private func selectFormat(_ device: AVCaptureDevice) -> Int {
        let formats1080 = device.formats.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dims.width == 1920 && dims.height == 1080
        }
        func supports(_ format: AVCaptureDevice.Format, _ fps: Double) -> Bool {
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
        }

        for fps in [60, 30] {
            guard let format = formats1080.first(where: { supports($0, Double(fps)) }) else { continue }
            do {
                try device.lockForConfiguration()
                device.activeFormat = format
                let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
                device.unlockForConfiguration()
                return fps
            } catch {
                continue
            }
        }
        return 30
    }

    // MARK: Stats (utility queue, 4 Hz)

    private func startStatsTimer(_ device: AVCaptureDevice) {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: statsQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            self?.onStats?(CameraStats.sample(device))
        }
        statsTimer = timer
        timer.resume()
    }

    // MARK: Preview + rotation (main thread)

    func attach(previewLayer layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        layer.session = session
        layer.videoGravity = .resizeAspectFill
        setupRotationIfReady()
    }

    private func setupRotationIfReady() {
        guard rotationCoordinator == nil, let device, let layer = previewLayer else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        rotationCoordinator = coordinator
        rotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.initial, .new]
        ) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async { self?.applyRotation(angle) }
        }
    }

    private func applyRotation(_ angle: CGFloat) {
        if let connection = previewLayer?.connection, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    // MARK: Frames (frame queue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        frameCount += 1
        let now = CACurrentMediaTime()
        if now - windowStart >= 1 {
            onFPS?(Double(frameCount) / (now - windowStart))
            frameCount = 0
            windowStart = now
        }

        onFrame?(buffer)
    }
}
