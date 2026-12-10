import AVFoundation
import UIKit

/// Which back camera to use. Raw values are stored in the `cameraLens` setting.
enum CameraLens: String {
    case wide
    case ultraWide

    var deviceType: AVCaptureDevice.DeviceType {
        self == .ultraWide ? .builtInUltraWideCamera : .builtInWideAngleCamera
    }

    static var stored: CameraLens {
        CameraLens(rawValue: UserDefaults.standard.string(forKey: SettingsKey.cameraLens) ?? "") ?? .wide
    }
}

/// Back wide or ultra-wide camera, 1080p, 60 fps when the device offers it (30 otherwise), BGRA frames.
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

    // Session queue only.
    private var wantsRunning = false
    private var lastInfo: String?
    private var currentInput: AVCaptureDeviceInput?
    private var currentLens = CameraLens.wide

    // Main thread only.
    private var device: AVCaptureDevice?
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    // Frame queue only.
    private var frameCount = 0
    private var windowStart = CACurrentMediaTime()

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.applyStoredLens()
        }
        let center = NotificationCenter.default
        center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] _ in
            self?.restartSoon()
        }
        center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: nil) { [weak self] note in
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            // Going to the background is handled by stop().
            if raw == AVCaptureSession.InterruptionReason.videoDeviceNotAvailableInBackground.rawValue { return }
            self?.onError?("CAMERA INTERRUPTED")
        }
        center.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.async {
                if let self, let info = self.lastInfo { self.onInfo?(info) }
            }
        }
    }

    /// Session queue work after a runtime error (for example media services were reset).
    private func restartSoon() {
        sessionQueue.asyncAfter(deadline: .now() + 0.5) { [self] in
            guard wantsRunning, configured, !session.isRunning else { return }
            session.startRunning()
        }
    }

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

    /// App went to the background: stop the camera and the stats timer.
    func stop() {
        sessionQueue.async { [self] in
            wantsRunning = false
            statsTimer?.cancel()
            statsTimer = nil
            if session.isRunning { session.stopRunning() }
        }
    }

    /// App is active again. Does not ask for permission a second time while the system dialog is up.
    func resume() {
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined { return }
        start()
    }

    private func run() {
        sessionQueue.async { [self] in
            wantsRunning = true
            if !configured {
                guard configure() else { return }
                configured = true
            }
            if !session.isRunning { session.startRunning() }
            if let device = currentInput?.device, statsTimer == nil { startStatsTimer(device) }
            if let info = lastInfo { onInfo?(info) }
        }
    }

    // MARK: Configuration (session queue)

    private func configure() -> Bool {
        var lens = CameraLens.stored
        if lens == .ultraWide, AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) == nil {
            lens = .wide
        }
        guard let device = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            onError?("NO BACK CAMERA AVAILABLE")
            return false
        }
        currentLens = lens
        currentInput = input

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
        lastInfo = "1080P\(fps)"
        onInfo?("1080P\(fps)")
        startStatsTimer(device)
        DispatchQueue.main.async { [self] in
            self.device = device
            setupRotationIfReady()
        }
        return true
    }

    // MARK: Lens switching

    /// Any thread. Switches the input when the stored lens differs from the active one.
    private func applyStoredLens() {
        sessionQueue.async { [self] in
            guard configured else { return }
            let wanted = CameraLens.stored
            guard wanted != currentLens else { return }
            switchLens(to: wanted)
        }
    }

    /// Session queue. Swaps the camera input live, then re-selects the format and rebuilds rotation.
    private func switchLens(to lens: CameraLens) {
        guard let device = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            // Remember the failure so we do not retry on every defaults change.
            currentLens = lens
            onError?(lens == .ultraWide ? "ULTRA-WIDE CAMERA NOT AVAILABLE" : "WIDE CAMERA NOT AVAILABLE")
            return
        }

        session.beginConfiguration()
        let old = currentInput
        if let old { session.removeInput(old) }
        if session.canAddInput(input) {
            session.addInput(input)
            currentInput = input
            currentLens = lens
        } else {
            if let old, session.canAddInput(old) { session.addInput(old) }
            currentLens = lens
            session.commitConfiguration()
            onError?("CANNOT SWITCH CAMERA LENS")
            return
        }
        session.sessionPreset = .hd1920x1080
        session.commitConfiguration()

        let fps = selectFormat(device)
        if let connection = output.connection(with: .video), connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
        onFieldOfView?(Double(device.activeFormat.videoFieldOfView))
        lastInfo = "1080P\(fps)"
        onInfo?("1080P\(fps)")
        startStatsTimer(device)
        DispatchQueue.main.async { [self] in
            self.device = device
            rotationObservation = nil
            rotationCoordinator = nil
            setupRotationIfReady()
        }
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
            let preview = coordinator.videoRotationAngleForHorizonLevelPreview
            let capture = coordinator.videoRotationAngleForHorizonLevelCapture
            DispatchQueue.main.async { self?.applyRotation(preview: preview, capture: capture) }
        }
    }

    private func applyRotation(preview: CGFloat, capture: CGFloat) {
        if let connection = previewLayer?.connection, connection.isVideoRotationAngleSupported(preview) {
            connection.videoRotationAngle = preview
        }
        // The frames we analyse are upright in the capture sense, so use the capture angle for them.
        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(capture) {
            connection.videoRotationAngle = capture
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
