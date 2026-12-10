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

/// Back wide or ultra-wide camera, 1080p, BGRA frames, at the frame rate of the performance profile (60, 45 or 30 fps;
/// the next lower rate the camera offers when it cannot do that).
final class CameraService: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()

    /// Called on the frame queue for every frame. Buffers are upright (rotated by the output connection).
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onFPS: ((Double) -> Void)?
    var onInfo: ((String) -> Void)?
    var onError: ((String) -> Void)?
    /// Called on a utility queue about 4 times per second.
    var onStats: ((CameraStats) -> Void)?
    /// Our speed in m/s (nil when unknown). Used for the motion shutter. Called on a utility queue.
    var egoSpeed: (() -> Double?)?
    /// Presentation timestamp of the frame being delivered to `onFrame` (host clock, same as CACurrentMediaTime).
    /// Only valid inside `onFrame`, on the frame queue.
    private(set) var lastCaptureTime: Double = 0
    private let statsQueue = DispatchQueue(label: "kestrel.camera.stats", qos: .utility)
    private var shutterCapped = false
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
    /// Frame rate asked for (the profile's), not necessarily the one the camera gave.
    private var requestedFPS = PerfProfile.current.cameraFPS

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
            self?.applyStoredProfile()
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

        requestedFPS = PerfProfile.current.cameraFPS
        let fps = selectFormat(device, target: requestedFPS)

        if let connection = output.connection(with: .video),
           connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }

        onFieldOfView?(Double(device.activeFormat.videoFieldOfView))
        lastInfo = "1080P\(fps)"
        announceFormat(fps)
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

        requestedFPS = PerfProfile.current.cameraFPS
        let fps = selectFormat(device, target: requestedFPS)
        if let connection = output.connection(with: .video), connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
        onFieldOfView?(Double(device.activeFormat.videoFieldOfView))
        lastInfo = "1080P\(fps)"
        announceFormat(fps)
        // A new format resets the exposure cap.
        statsQueue.async { [self] in shutterCapped = false }
        startStatsTimer(device)
        DispatchQueue.main.async { [self] in
            self.device = device
            rotationObservation = nil
            rotationCoordinator = nil
            setupRotationIfReady()
        }
    }

    /// Session queue. Reports the format in use, and says so on the HUD when the camera cannot reach the profile's rate.
    private func announceFormat(_ fps: Int) {
        onInfo?("1080P\(fps)")
        if fps < requestedFPS { onError?("CAMERA: \(requestedFPS) FPS NOT AVAILABLE, USING \(fps)") }
    }

    /// Session queue. The profile changed: move the camera to its frame rate (same lens, usually a new format).
    private func applyStoredProfile() {
        sessionQueue.async { [self] in
            guard configured, let device = currentInput?.device else { return }
            let target = PerfProfile.current.cameraFPS
            guard target != requestedFPS else { return }
            requestedFPS = target
            let fps = selectFormat(device, target: target)
            onFieldOfView?(Double(device.activeFormat.videoFieldOfView))
            lastInfo = "1080P\(fps)"
            announceFormat(fps)
            // A new format resets the exposure cap.
            statsQueue.async { [self] in shutterCapped = false }
        }
    }

    /// Picks a 1080p format that can run at `target` fps (60, 45 or 30), else the next lower rate down to 30.
    /// Among the formats that can, the one with the lowest top frame rate wins: it is the least demanding mode of the
    /// sensor. The frame duration is pinned to the rate, so the auto-exposure time never exceeds 1/fps. Returns the fps used.
    private func selectFormat(_ device: AVCaptureDevice, target: Int) -> Int {
        let formats1080 = device.formats.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dims.width == 1920 && dims.height == 1080
        }
        func supports(_ format: AVCaptureDevice.Format, _ fps: Double) -> Bool {
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
        }
        func topRate(_ format: AVCaptureDevice.Format) -> Double {
            format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
        }

        var ladder = [target]
        for rate in [60, 45, 30] where rate < target { ladder.append(rate) }
        for fps in ladder {
            let candidates = formats1080.enumerated()
                .filter { supports($0.element, Double(fps)) }
                .sorted { a, b in
                    let ra = topRate(a.element)
                    let rb = topRate(b.element)
                    return ra != rb ? ra < rb : a.offset < b.offset
                }
            guard let format = candidates.first?.element else { continue }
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
            let stats = CameraStats.sample(device)
            self?.onStats?(stats)
            self?.updateMotionShutter(device, stats: stats)
        }
        statsTimer = timer
        timer.resume()
    }

    // MARK: Motion shutter (utility queue, 4 Hz)

    /// While driving (> 5 m/s) in good light, limit the auto-exposure time to 1/250 s so frames are sharper for the
    /// detector. Released when slower, when the light drops (ISO high), or when the setting is off.
    private func updateMotionShutter(_ device: AVCaptureDevice, stats: CameraStats) {
        let speed = egoSpeed?() ?? 0
        let enabled = Settings.motionShutter
        let want: Bool
        if shutterCapped {
            want = enabled && speed > 3 && stats.iso < 1000
        } else {
            want = enabled && speed > 5 && stats.iso > 0 && stats.iso <= 320
        }
        guard want != shutterCapped else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if want {
                let format = device.activeFormat
                let wanted = CMTime(value: 1, timescale: 250)
                let low = format.minExposureDuration
                let high = format.maxExposureDuration
                guard CMTimeCompare(wanted, low) >= 0, CMTimeCompare(wanted, high) <= 0 else { return }
                device.activeMaxExposureDuration = wanted
            } else {
                device.activeMaxExposureDuration = .invalid
            }
            shutterCapped = want
        } catch {
            return
        }
    }

    // MARK: Preview + rotation (main thread)

    func attach(previewLayer layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        layer.session = session
        layer.videoGravity = .resizeAspectFill
        disablePreviewStabilization()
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

    /// Video stabilisation adds latency and shifts the picture, so boxes would no longer line up. Keep it off.
    private func disablePreviewStabilization() {
        if let connection = previewLayer?.connection, connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
    }

    private func applyRotation(preview: CGFloat, capture: CGFloat) {
        MotionService.shared.setCaptureAngle(Double(capture))
        disablePreviewStabilization()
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
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        lastCaptureTime = (pts.isFinite && abs(now - pts) < 1.0) ? pts : now
        if now - windowStart >= 1 {
            onFPS?(Double(frameCount) / (now - windowStart))
            frameCount = 0
            windowStart = now
        }

        onFrame?(buffer)
    }
}
