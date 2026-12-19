import AVFoundation
import UIKit

enum CameraLens: String, Sendable {
    case wide
    case ultraWide

    var deviceType: AVCaptureDevice.DeviceType {
        self == .ultraWide ? .builtInUltraWideCamera : .builtInWideAngleCamera
    }

    static var stored: CameraLens {
        SettingsStore.standard[SettingsKey.cameraLens]
    }
}

enum CameraPosition: String, Sendable {
    case back
    case front

    static var stored: CameraPosition {
        SettingsStore.standard[NightVisionKey.cameraPosition]
    }
}

struct CameraSource: Equatable {
    var position: CameraPosition
    var nightVision: Bool

    var sensor: DepthSensor { DepthSensor(position: position) }
}

final class CameraService: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureDataOutputSynchronizerDelegate {
    let session = AVCaptureSession()

    var onFrame: ((CVPixelBuffer) -> Void)?
    var onDepth: ((DepthFrame) -> Void)?
    var onSource: ((CameraSource) -> Void)?
    var onAmbientLight: ((Float) -> Void)?
    var onFPS: ((Double) -> Void)?
    var onInfo: ((String) -> Void)?
    var onError: ((String) -> Void)?

    var onStats: ((CameraStats) -> Void)?

    var egoSpeed: (() -> Double?)?

    private(set) var lastCaptureTime: Double = 0
    private let statsQueue = DispatchQueue(label: "kestrel.camera.stats", qos: .utility)
    private var shutterCapped = false
    private var statsTimer: DispatchSourceTimer?

    var onFieldOfView: ((Double) -> Void)?

    private let sessionQueue = DispatchQueue(label: "kestrel.camera.session")
    private let frameQueue = DispatchQueue(label: "kestrel.camera.frames", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private var configured = false

    private var wantsRunning = false
    private var lastInfo: String?
    private var currentInput: AVCaptureDeviceInput?
    private var currentLens = CameraLens.wide
    private var currentPosition = CameraPosition.back
    private var currentNight = false
    private let depthOutput = AVCaptureDepthDataOutput()
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private var synchronizedVideo: CVPixelBuffer?

    private var requestedFPS = PerfProfile.current.cameraFPS

    private var device: AVCaptureDevice?
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    private var frameCount = 0
    private var windowStart = CACurrentMediaTime()
    private var settingsObservation: SettingsObservation?

    override init() {
        super.init()
        NightVisionSupport.clearFailures()
        settingsObservation = SettingsStore.standard.observe(
            [NightVisionKey.cameraPosition, NightVisionKey.nightVision, NightVisionKey.failedSensors,
             SettingsKey.cameraLens, SettingsKey.perfProfile]
        ) { [weak self] in
            self?.applyStoredSource()
            self?.applyStoredLens()
            self?.applyStoredProfile()
        }
        let center = NotificationCenter.default
        center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] _ in
            self?.restartSoon()
        }
        center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: nil) { [weak self] note in
            let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int

            if raw == AVCaptureSession.InterruptionReason.videoDeviceNotAvailableInBackground.rawValue { return }
            self?.onError?("Camera interrupted")
        }
        center.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.async {
                if let self, let info = self.lastInfo { self.onInfo?(info) }
            }
        }
    }

    private func restartSoon() {
        sessionQueue.asyncAfter(deadline: .now() + 0.5) { [self] in
            guard wantsRunning, configured, !session.isRunning else { return }
            session.startRunning()
        }
    }

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            run()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                if granted {
                    self?.run()
                } else {
                    self?.onError?("Camera access denied")
                }
            }
        default:
            onError?("Camera access denied. Enable it in Settings.")
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            wantsRunning = false
            statsTimer?.cancel()
            statsTimer = nil
            if session.isRunning { session.stopRunning() }
        }
    }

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
            if let device = currentInput?.device {
                onFieldOfView?(currentPosition == .front ? 0 : Double(device.activeFormat.videoFieldOfView))
            }
            if let info = lastInfo { onInfo?(info) }
        }
    }

    private func configure() -> Bool {
        let position = CameraPosition.stored
        return installSource(position: position, night: wantsNight(position))
    }

    private func wantsNight(_ position: CameraPosition) -> Bool {
        NightVisionSettings.enabled && NightVisionSupport.isAvailable(at: position)
    }

    private func applyStoredSource() {
        sessionQueue.async { [self] in
            guard configured else { return }
            let position = CameraPosition.stored
            let night = wantsNight(position)
            guard position != currentPosition || night != currentNight else { return }
            installSource(position: position, night: night)
        }
    }

    private func revertStoredPosition() {
        let position = currentPosition
        DispatchQueue.main.async {
            SettingsStore.standard[NightVisionKey.cameraPosition] = position
        }
    }

    @discardableResult
    private func installSource(position: CameraPosition, night: Bool) -> Bool {
        var lens = CameraLens.stored
        if position == .back, lens == .ultraWide,
           AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) == nil {
            lens = .wide
        }
        guard let device = Self.captureDevice(position: position, night: night, lens: lens),
              let input = try? AVCaptureDeviceInput(device: device) else {
            if night { return fallBackFromNight(position: position) }
            onError?(position == .front ? "Front camera not available" : "No back camera available")
            revertStoredPosition()
            return false
        }

        stopSynchronizer()
        let previous = currentInput
        session.beginConfiguration()
        if let previous { session.removeInput(previous) }
        guard session.canAddInput(input) else {
            if let previous, session.canAddInput(previous) { session.addInput(previous) }
            session.commitConfiguration()
            if night { return fallBackFromNight(position: position) }
            onError?("Cannot add camera input")
            revertStoredPosition()
            return false
        }
        session.addInput(input)
        session.sessionPreset = night ? .inputPriority : .hd1920x1080

        if !session.outputs.contains(output) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: frameQueue)
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                onError?("Cannot add video output")
                return false
            }
            session.addOutput(output)
        }

        var depthAttached = false
        if night {
            if !session.outputs.contains(depthOutput) {
                depthOutput.isFilteringEnabled = true
                depthOutput.alwaysDiscardsLateDepthData = true
                if session.canAddOutput(depthOutput) { session.addOutput(depthOutput) }
            }
            depthAttached = session.outputs.contains(depthOutput)
        } else if session.outputs.contains(depthOutput) {
            session.removeOutput(depthOutput)
        }
        session.commitConfiguration()

        currentInput = input
        currentPosition = position
        currentNight = false
        if night, !depthAttached { return fallBackFromNight(position: position) }

        let fps: Int
        if night {
            guard let depthFPS = selectDepthFormat(device, prefersFullHD: position == .back) else {
                return fallBackFromNight(position: position)
            }
            fps = depthFPS
        } else {
            requestedFPS = PerfProfile.current.cameraFPS
            fps = selectFormat(device, target: requestedFPS)
        }
        currentNight = night

        configureConnections(front: position == .front)
        if night { startSynchronizer() }

        onFieldOfView?(position == .front ? 0 : Double(device.activeFormat.videoFieldOfView))
        if night {
            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            lastInfo = "\(dims.height)P\(fps)"
            onInfo?(lastInfo ?? "")
        } else {
            lastInfo = "1080P\(fps)"
            announceFormat(fps)
        }
        onSource?(CameraSource(position: position, nightVision: night))

        statsQueue.async { [self] in shutterCapped = false }
        startStatsTimer(device)
        DispatchQueue.main.async { [self] in
            self.device = device
            rotationObservation = nil
            rotationCoordinator = nil
            setupRotationIfReady()
        }
        return true
    }

    private func fallBackFromNight(position: CameraPosition) -> Bool {
        let sensor = DepthSensor(position: position)
        DispatchQueue.main.async { NightVisionSupport.markFailed(sensor) }
        onError?("\(sensor.title) night vision could not start. Using the normal camera")
        return installSource(position: position, night: false)
    }

    private static func captureDevice(position: CameraPosition, night: Bool, lens: CameraLens) -> AVCaptureDevice? {
        switch (position, night) {
        case (.front, true):
            return AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        case (.front, false):
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        case (.back, true):
            return AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
        case (.back, false):
            return AVCaptureDevice.default(lens.deviceType, for: .video, position: .back)
        }
    }

    private func configureConnections(front: Bool) {
        if let connection = output.connection(with: .video) {
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .off
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = front
            }
        }
        if let connection = depthOutput.connection(with: .depthData), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
    }

    private func startSynchronizer() {
        let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [output, depthOutput])
        sync.setDelegate(self, queue: frameQueue)
        synchronizer = sync
    }

    private func stopSynchronizer() {
        guard synchronizer != nil else { return }
        synchronizer = nil
        output.setSampleBufferDelegate(self, queue: frameQueue)
    }

    private func selectDepthFormat(_ device: AVCaptureDevice, prefersFullHD: Bool) -> Int? {
        let accepted: Set<OSType> = [kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DepthFloat32]
        func supportsThirty(_ format: AVCaptureDevice.Format) -> Bool {
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && 30 <= $0.maxFrameRate }
        }
        func topRate(_ format: AVCaptureDevice.Format) -> Int {
            Int(format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0)
        }
        func supports(_ format: AVCaptureDevice.Format, _ rate: Int) -> Bool {
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(rate) && Double(rate) <= $0.maxFrameRate }
        }
        var best: (video: AVCaptureDevice.Format, depth: AVCaptureDevice.Format, score: Int, rate: Int)?
        for video in device.formats {
            let videoDims = CMVideoFormatDescriptionGetDimensions(video.formatDescription)
            guard videoDims.width <= 1920, supportsThirty(video) else { continue }
            for depth in video.supportedDepthDataFormats {
                let subtype = CMFormatDescriptionGetMediaSubType(depth.formatDescription)
                guard accepted.contains(subtype), supportsThirty(depth) else { continue }
                let depthDims = CMVideoFormatDescriptionGetDimensions(depth.formatDescription)
                let depthArea = Int(depthDims.width) * Int(depthDims.height)
                let videoArea = Int(videoDims.width) * Int(videoDims.height)
                let half = subtype == kCVPixelFormatType_DepthFloat16 ? 1 : 0
                let fullHD = prefersFullHD && videoDims.width == 1920 && videoDims.height == 1080
                let aligned = abs(Double(videoDims.width) / Double(videoDims.height) - Double(depthDims.width) / Double(depthDims.height)) < 0.02
                let rate = min(60, topRate(video), topRate(depth))
                guard rate >= 30, supports(video, rate), supports(depth, rate) else { continue }
                let formatScore = depthArea * 20_000_000 + rate * 1_000_000_000 + (aligned ? 100_000_000 : 0) + videoArea * 2 + half
                let score = (fullHD ? 100_000_000_000_000 : 0) + formatScore
                if best == nil || score > best!.score { best = (video, depth, score, rate) }
            }
        }
        guard let best else { return nil }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = best.video
            device.activeDepthDataFormat = best.depth
            let duration = CMTime(value: 1, timescale: CMTimeScale(best.rate))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
        } catch {
            return nil
        }
        return best.rate
    }

    private func applyStoredLens() {
        sessionQueue.async { [self] in
            guard configured, currentPosition == .back, !currentNight else { return }
            let wanted = CameraLens.stored
            guard wanted != currentLens else { return }
            switchLens(to: wanted)
        }
    }

    private func switchLens(to lens: CameraLens) {
        guard let device = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            currentLens = lens
            onError?(lens == .ultraWide ? "Ultra-wide camera not available" : "Wide camera not available")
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
            onError?("Cannot switch camera lens")
            return
        }
        session.sessionPreset = .hd1920x1080
        session.commitConfiguration()

        requestedFPS = PerfProfile.current.cameraFPS
        let fps = selectFormat(device, target: requestedFPS)
        configureConnections(front: false)
        onFieldOfView?(Double(device.activeFormat.videoFieldOfView))
        lastInfo = "1080P\(fps)"
        announceFormat(fps)

        statsQueue.async { [self] in shutterCapped = false }
        startStatsTimer(device)
        DispatchQueue.main.async { [self] in
            self.device = device
            rotationObservation = nil
            rotationCoordinator = nil
            setupRotationIfReady()
        }
    }

    private func announceFormat(_ fps: Int) {
        onInfo?("1080P\(fps)")
        if fps < requestedFPS { onError?("\(requestedFPS) fps not available, using \(fps)") }
    }

    private func applyStoredProfile() {
        sessionQueue.async { [self] in
            guard configured, !currentNight, let device = currentInput?.device else { return }
            let target = PerfProfile.current.cameraFPS
            guard target != requestedFPS else { return }
            requestedFPS = target
            let fps = selectFormat(device, target: target)
            onFieldOfView?(Double(device.activeFormat.videoFieldOfView))
            lastInfo = "1080P\(fps)"
            announceFormat(fps)

            statsQueue.async { [self] in shutterCapped = false }
        }
    }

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

    func setScanLock(_ locked: Bool) {
        sessionQueue.async { [self] in
            guard let device = currentInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if locked {
                    if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                    if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
                    if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                } else {
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        device.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                }
                ScanLog.shared.add(locked ? "exposure and white balance locked" : "exposure and white balance released")
            } catch {
                ScanLog.shared.add("exposure lock failed")
            }
        }
    }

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

        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(capture) {
            connection.videoRotationAngle = capture
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        deliver(buffer, sampleBuffer: sampleBuffer)
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        synchronizedVideo = nil
        if let video = collection.synchronizedData(for: output) as? AVCaptureSynchronizedSampleBufferData,
           !video.sampleBufferWasDropped,
           let buffer = CMSampleBufferGetImageBuffer(video.sampleBuffer) {
            synchronizedVideo = buffer
            deliver(buffer, sampleBuffer: video.sampleBuffer)
        }
        if let depth = collection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
           !depth.depthDataWasDropped {
            emitDepth(depth.depthData, time: CMTimeGetSeconds(depth.timestamp))
        }
    }

    private func deliver(_ buffer: CVPixelBuffer, sampleBuffer: CMSampleBuffer) {
        frameCount += 1
        let now = CACurrentMediaTime()
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        lastCaptureTime = (pts.isFinite && abs(now - pts) < 1.0) ? pts : now
        if now - windowStart >= 1 {
            onFPS?(Double(frameCount) / (now - windowStart))
            frameCount = 0
            windowStart = now
        }
        if frameCount % 15 == 0, NightVisionSupport.isAvailable(at: currentPosition), let light = AmbientLight.measure(buffer) {
            onAmbientLight?(light)
        }

        onFrame?(buffer)
    }

    private func emitDepth(_ data: AVDepthData, time: Double) {
        var depth = data
        let type = data.depthDataType
        if type != kCVPixelFormatType_DepthFloat16 && type != kCVPixelFormatType_DepthFloat32 {
            depth = data.converting(toDepthDataType: kCVPixelFormatType_DepthFloat16)
        }
        let map = depth.depthDataMap
        let width = Float(CVPixelBufferGetWidth(map))
        let height = Float(CVPixelBufferGetHeight(map))
        var intrinsics = SIMD4<Float>(width / 1.4, width / 1.4, width / 2, height / 2)
        if let calibration = depth.cameraCalibrationData {
            let matrix = calibration.intrinsicMatrix
            let reference = calibration.intrinsicMatrixReferenceDimensions
            if reference.width > 0, reference.height > 0 {
                let scaleX = width / Float(reference.width)
                let scaleY = height / Float(reference.height)
                intrinsics = SIMD4<Float>(matrix.columns.0.x * scaleX, matrix.columns.1.y * scaleY,
                                          matrix.columns.2.x * scaleX, matrix.columns.2.y * scaleY)
            }
        }
        let position = currentPosition
        let shown = NightVisionSettings.orientation(for: position)
        NightVisionDiagnostics.publish(position: position, shown: shown,
                                       automatic: NightVisionSettings.automaticOrientation(for: position),
                                       connectionAngle: alignVideoRotation(),
                                       width: Int(width), height: Int(height))
        onDepth?(DepthFrame(buffer: map, intrinsics: intrinsics, orientation: shown,
                            imageOrientation: .videoFrame(position: position),
                            sensor: DepthSensor(position: position), time: time, colour: synchronizedVideo))
    }

    private func alignVideoRotation() -> Double {
        guard let connection = output.connection(with: .video) else { return 0 }
        let target = CGFloat(MotionService.shared.captureAngle)
        if connection.videoRotationAngle != target, connection.isVideoRotationAngleSupported(target) {
            connection.videoRotationAngle = target
        }
        return Double(connection.videoRotationAngle)
    }
}
