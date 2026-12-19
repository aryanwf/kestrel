import Observation
import Metal
import UIKit
import QuartzCore
import simd

enum ScanPreset: String, CaseIterable, Identifiable {
    case face
    case bust
    case large

    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: return "Face or object"
        case .bust: return "Bust"
        case .large: return "Large"
        }
    }

    var size: Float {
        switch self {
        case .face: return 0.6
        case .bust: return 1.0
        case .large: return 1.6
        }
    }

    var next: ScanPreset {
        switch self {
        case .face: return .bust
        case .bust: return .large
        case .large: return .face
        }
    }

    var headRegion: HeadRegion {
        switch self {
        case .face:
            return HeadRegion(centre: SIMD3(0, -0.04, 0.04), sideways: 0.17, up: 0.22, down: 0.32, depth: 0.2, depthMargin: 0.06)
        case .bust, .large:
            return HeadRegion(centre: SIMD3(0, -0.22, 0.02), sideways: 0.4, up: 0.4, down: 0.45, depth: 0.35, depthMargin: 0.3)
        }
    }
}

struct HeadRegion {
    let centre: SIMD3<Float>
    let sideways: Float
    let up: Float
    let down: Float
    let depth: Float
    let depthMargin: Float
}

enum ScanMode: String, CaseIterable, Identifiable {
    case head
    case orbit
    case turntable

    var id: String { rawValue }

    var title: String {
        switch self {
        case .head: return "Head turns, phone stays"
        case .orbit: return "Phone moves around"
        case .turntable: return "Object turns, phone stays"
        }
    }

    var shortTitle: String {
        switch self {
        case .head: return "Head"
        case .orbit: return "Orbit"
        case .turntable: return "Turntable"
        }
    }

    var symbol: String {
        switch self {
        case .head: return "face.smiling"
        case .orbit: return "arrow.triangle.2.circlepath"
        case .turntable: return "rotate.3d"
        }
    }

    var logName: String {
        switch self {
        case .head: return "face"
        case .orbit: return "orbit"
        case .turntable: return "turntable"
        }
    }
}

@Observable
final class ScanSession: @unchecked Sendable {
    enum Phase: Equatable {
        case idle
        case scanning
        case finishing
    }

    static let segmentCount = 16
    private static let baselineFrames = 8
    private static let warmupFrames = 8
    private static let healthyInlierFraction: Float = 0.3
    private static let summaryInterval = 2.0
    private static let diagnosticsInterval = 0.25
    private static let cameraHandoverDelay = 0.35
    private static let cameraReturnDelay = 0.25

    private(set) var phase: Phase = .idle
    private(set) var segments = [Bool](repeating: false, count: ScanSession.segmentCount)
    private(set) var bins = [Bool](repeating: false, count: HeadCoverage.binCount)
    private(set) var target: HeadCoverage.Target?
    private(set) var coverage = 0
    private(set) var distance: Float?
    private(set) var tracking = true
    private(set) var faceVisible = true
    private(set) var suggestFinish = false
    private(set) var startHint: String?
    private(set) var notice: String?
    private(set) var failure: String?
    private(set) var reducedDetail = false
    private(set) var logCount = 0
    private(set) var textureProgress: Double?
    private(set) var finishingNote: String?
    private(set) var loopClosed: String?
    var preset: ScanPreset = .face
    var mode: ScanMode = .head
    var finished: ScanRecord?

    @ObservationIgnored var onActiveChange: ((Bool) -> Void)?
    @ObservationIgnored var onCameraRelease: ((Bool) -> Void)?
    @ObservationIgnored var onCaptureLock: ((Bool) -> Void)?
    var isScanning: Bool { phase == .scanning }
    var isHeadScan: Bool { phase == .scanning && activeMode == .head }
    var previewMirrored: Bool { NightVisionSettings.orientation(for: position).mirrored }

    private let engine: NightVisionEngine?
    private let fusion: ScanFusion?
    private let motion = ScanMotion()
    private let keyframes = ScanKeyframeRecorder()
    @ObservationIgnored private lazy var faceSession = FaceTrackingSession()
    @ObservationIgnored private var preview: ScanPreview?
    @ObservationIgnored private var position = CameraPosition.front
    @ObservationIgnored private var activeMode = ScanMode.head
    @ObservationIgnored private var gravityDown: SIMD3<Float>?
    @ObservationIgnored private var azimuthReference = SIMD3<Float>(0, 0, -1)
    @ObservationIgnored private var frameCount = 0
    @ObservationIgnored private var encodedFrames = 0
    @ObservationIgnored private var startTime = 0.0
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?
    @ObservationIgnored private var hintToken = 0
    @ObservationIgnored private var loopToken = 0
    @ObservationIgnored private var headDistance: Float = 0.4
    @ObservationIgnored private var coverageModel = HeadCoverage()
    @ObservationIgnored private var baselineYaw: Float = 0
    @ObservationIgnored private var baselinePitch: Float = 0
    @ObservationIgnored private var baselineCount = 0
    @ObservationIgnored private var integratedFrames = 0
    @ObservationIgnored private var matching = true
    @ObservationIgnored private var lastSummary = 0.0
    @ObservationIgnored private var lastDiagnostics = 0.0

    init(engine: NightVisionEngine?) {
        self.engine = engine
        fusion = engine.flatMap { ScanFusion(device: $0.device) }
        fusion?.onFrame = { [weak self] state, integrated in
            DispatchQueue.main.async { self?.receive(state, integrated: integrated) }
        }
        fusion?.onInput = { [weak self] state, input, integrated in
            self?.keyframes.consider(state, input, integrated: integrated)
        }
        keyframes.onLoopClosed = { [weak self] drift, turn in self?.announceLoop(drift: drift, turn: turn) }
    }

    var isSupported: Bool { fusion != nil }

    var guidance: String {
        if activeMode == .head, phase == .scanning {
            if !faceVisible { return "Face the camera to continue" }
            if suggestFinish { return "Nearly done. Tap stop to finish" }
            if !matching { return "Hold still, matching your face" }
            return coverageModel.guidance()
        }
        if !tracking { return "Tracking lost: move back slowly" }
        switch activeMode {
        case .turntable: return "Turn the object slowly"
        default: return position == .front ? "Turn your head slowly" : "Move around the object slowly"
        }
    }

    var needsAttention: Bool {
        activeMode == .head && phase == .scanning ? !(faceVisible && matching) : !tracking
    }

    var elapsed: Double { startTime > 0 ? CACurrentMediaTime() - startTime : 0 }

    func availableModes(for position: CameraPosition) -> [ScanMode] {
        position == .front && FaceTrackingSession.isSupported ? [.head, .orbit, .turntable] : [.orbit, .turntable]
    }

    func effectiveMode(for position: CameraPosition) -> ScanMode {
        let modes = availableModes(for: position)
        return modes.contains(mode) ? mode : modes[0]
    }

    func cycleMode(for position: CameraPosition) {
        let modes = availableModes(for: position)
        let current = effectiveMode(for: position)
        guard let index = modes.firstIndex(of: current) else { return }
        mode = modes[(index + 1) % modes.count]
    }

    func copyLog() {
        UIPasteboard.general.string = ScanLog.shared.text()
    }

    func start(position: CameraPosition) {
        guard phase == .idle, let engine, let fusion else { return }
        let chosen = effectiveMode(for: position)
        if chosen != .head, engine.snapshot() == nil {
            show(failure: "Depth is not ready yet")
            return
        }
        self.position = position
        activeMode = chosen
        let thermal = ProcessInfo.processInfo.thermalState
        let reduced = thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let setup = chosen == .head ? headSetup(reduced: reduced) : objectSetup(engine, reduced: reduced)
        guard fusion.begin(setup) else {
            show(failure: "Scanning could not start")
            return
        }
        ScanLog.shared.reset(header: "scan start \(chosen.logName) \(preset.rawValue) \(Int(preset.size * 100))cm "
            + "\(setup.resolution)^3 thermal \(thermal.rawValue)")
        gravityDown = nil
        keyframes.begin(centre: fusion.volumeCentre, capacity: reduced ? ScanKeyframeRecorder.reducedCapacity : ScanKeyframeRecorder.normalCapacity,
                         detectsLoops: chosen != .head)
        segments = [Bool](repeating: false, count: Self.segmentCount)
        coverageModel = HeadCoverage()
        bins = coverageModel.filled
        target = coverageModel.target
        baselineYaw = 0
        baselinePitch = 0
        baselineCount = 0
        integratedFrames = 0
        matching = true
        suggestFinish = false
        faceVisible = true
        lastSummary = 0
        lastDiagnostics = 0
        coverage = 0
        distance = nil
        tracking = true
        notice = nil
        failure = nil
        reducedDetail = reduced
        frameCount = 0
        encodedFrames = 0
        startTime = CACurrentMediaTime()
        engine.setScanCapture(true)
        phase = .scanning
        onActiveChange?(true)
        if chosen == .head {
            beginFaceTracking(engine)
        } else {
            motion.start()
            onCaptureLock?(true)
        }
        logCount = ScanLog.shared.count
        showStartHint()
        observeThermal()
    }

    private func headSetup(reduced: Bool) -> ScanVolumeSetup {
        let size = preset.size
        let centre = preset.headRegion.centre
        return ScanVolumeSetup(origin: centre - SIMD3(repeating: size / 2), size: size,
                               resolution: reduced ? 128 : 256, maxWeight: 64, truncationVoxels: 5)
    }

    private func objectSetup(_ engine: NightVisionEngine, reduced: Bool) -> ScanVolumeSetup {
        let size = preset.size
        let shown = NightVisionSettings.orientation(for: position)
        var centre = SIMD3<Float>(0, 0, 0.5)
        if let nearest = engine.clusters().min(by: { $0.depth < $1.depth }) {
            let x = (nearest.bounds.x + nearest.bounds.z) / 2
            let y = (nearest.bounds.y + nearest.bounds.w) / 2
            centre = SIMD3(shown.mirrored ? -x : x, y, nearest.depth + min(0.12, size * 0.2))
        } else if position == .back {
            centre.z = 1.0
        }
        let horizontal = -centre
        azimuthReference = simd_length(SIMD2(horizontal.x, horizontal.z)) > 0.01 ? simd_normalize(horizontal) : SIMD3(0, 0, -1)
        return ScanVolumeSetup(origin: centre - SIMD3(repeating: size / 2), size: size,
                               resolution: reduced ? 128 : 256, maxWeight: 64, truncationVoxels: 5)
    }

    private func beginFaceTracking(_ engine: NightVisionEngine) {
        onCameraRelease?(true)
        faceSession.onFrame = { [weak engine] frame in engine?.ingest(frame) }
        faceSession.onFaceVisible = { [weak self] visible in
            DispatchQueue.main.async { self?.faceChanged(visible) }
        }
        faceSession.onFailure = { [weak self] message in
            DispatchQueue.main.async { self?.abort(message) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cameraHandoverDelay) { [weak self] in
            guard let self, self.phase == .scanning, self.activeMode == .head else { return }
            self.faceSession.start()
        }
    }

    private func faceChanged(_ visible: Bool) {
        guard phase == .scanning, activeMode == .head, faceVisible != visible else { return }
        faceVisible = visible
        ScanLog.shared.add(visible ? "face found" : "face lost, integration paused")
        logCount = ScanLog.shared.count
    }

    private func announceLoop(drift: Float, turn: Float) {
        guard phase == .scanning else { return }
        let text = String(format: "Loop closed \u{00B7} %.1f cm, %.1f\u{00B0}", drift * 100, turn)
        loopClosed = text
        loopToken += 1
        let token = loopToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self, self.loopToken == token else { return }
            self.loopClosed = nil
        }
    }

    private func abort(_ message: String) {
        guard phase == .scanning else { return }
        cancel()
        show(failure: message)
    }

    private func showStartHint() {
        hintToken += 1
        let token = hintToken
        switch activeMode {
        case .head:
            startHint = "Look at the camera, then turn your head slowly. Keep your shoulders still."
        case .turntable:
            startHint = "Keep the phone still and turn the object slowly. Works best 0.2 to 1 m away."
        case .orbit:
            startHint = position == .front
                ? "Works best 0.2 to 1 m away. Move the phone slowly around the object."
                : "Works best 0.3 to 3 m away. Move around the object slowly."
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.hintToken == token else { return }
            self.startHint = nil
        }
    }

    private func observeThermal() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.thermalChanged() }
    }

    private func thermalChanged() {
        guard phase == .scanning else { return }
        let state = ProcessInfo.processInfo.thermalState
        if state == .critical {
            stop()
        } else if state == .serious, !reducedDetail {
            reducedDetail = fusion?.halveResolution() ?? false
            if reducedDetail {
                notice = "Reduced detail to keep the phone cool"
                keyframes.limit(to: ScanKeyframeRecorder.reducedCapacity)
            }
        }
    }

    func encodeFrame(into commands: MTLCommandBuffer) {
        guard phase == .scanning, let fusion, let engine, let input = engine.takeScanInput() else { return }
        frameCount += 1
        let integrating = !reducedDetail || frameCount % 2 == 0
        let encoded: Bool
        switch activeMode {
        case .head:
            encoded = encodeHead(input, fusion: fusion, integrating: integrating, into: commands)
        case .orbit, .turntable:
            encoded = encodeObject(input, fusion: fusion, integrating: integrating, into: commands)
        }
        if encoded { encodedFrames += 1 }
    }

    private func encodeHead(_ input: ScanInput, fusion: ScanFusion, integrating: Bool, into commands: MTLCommandBuffer) -> Bool {
        guard let head = input.head, head.tracked else { return false }
        let cameraToHead = head.headToCamera.inverse
        headDistance = head.originDepth
        let region = preset.headRegion
        let mask = ScanMask.ellipsoid(cameraToVolume: cameraToHead, centre: region.centre, sideways: region.sideways,
                                      up: region.up, down: region.down, depth: region.depth,
                                      farthest: head.originDepth + region.depthMargin)
        return fusion.encode(input, guess: matrix_identity_float4x4, integrating: integrating, fillHoles: true,
                             mask: mask, seed: cameraToHead, into: commands)
    }

    private func encodeObject(_ input: ScanInput, fusion: ScanFusion, integrating: Bool, into commands: MTLCommandBuffer) -> Bool {
        let moving = activeMode == .orbit
        let guess = moving ? motion.rotationGuess(rearCamera: position == .back) : matrix_identity_float4x4
        let half = fusion.volumeSize / 2
        let mask = ScanMask.box(cameraToVolume: matrix_identity_float4x4, centre: fusion.volumeCentre,
                                half: moving ? half + 0.03 : half, followsCamera: moving)
        return fusion.encode(input, guess: guess, integrating: integrating, fillHoles: true, mask: mask, into: commands)
    }

    func drawPreview(_ encoder: MTLRenderCommandEncoder, size: CGSize, focal: Float, scale: Float, yaw: Float, pitch: Float) {
        guard phase == .scanning, let fusion, let engine else { return }
        if preview == nil { preview = ScanPreview(device: engine.device, colourFormat: .bgra8Unorm) }
        preview?.draw(encoder, fusion: fusion, size: size, focal: focal, scale: scale, yaw: yaw, pitch: pitch,
                      mirrored: fusion.lastDisplayMirrored, tint: SIMD4(0.36, 0.86, 1.0, 0),
                      pivot: activeMode == .head ? headDistance : nil)
    }

    private func receive(_ state: ScanPoseState, integrated: Bool) {
        guard phase == .scanning, let fusion else { return }
        publishDiagnostics(state)
        if activeMode == .head {
            receiveHead(state, integrated: integrated)
        } else {
            receiveObject(state, fusion: fusion)
        }
        logCount = ScanLog.shared.count
    }

    private func receiveHead(_ state: ScanPoseState, integrated: Bool) {
        let metres = simd_length(state.position)
        if distance == nil || abs((distance ?? 0) - metres) > 0.01 { distance = metres }
        guard faceVisible, integrated else { return }
        integratedFrames += 1
        let agrees = integratedFrames <= Self.warmupFrames || state.last.w >= Self.healthyInlierFraction
        if matching != agrees {
            matching = agrees
            ScanLog.shared.add(String(format: agrees ? "icp agrees inl %.0f%% rms %.1fmm" : "icp disagrees inl %.0f%% rms %.1fmm",
                                      state.last.w * 100, state.last.y * 1000))
        }
        let tracked = agrees && state.isTracking
        if tracking != tracked { tracking = tracked }
        guard agrees else { return }

        let position = state.position
        let horizontal = simd_length(SIMD2(position.x, position.z))
        guard horizontal > 0.05 else { return }
        let yaw = atan2(position.x, position.z) * 180 / .pi
        let pitch = atan2(position.y, horizontal) * 180 / .pi
        if baselineCount < Self.baselineFrames {
            baselineYaw += yaw
            baselinePitch += pitch
            baselineCount += 1
            if baselineCount == Self.baselineFrames {
                baselineYaw /= Float(Self.baselineFrames)
                baselinePitch /= Float(Self.baselineFrames)
                ScanLog.shared.add(String(format: "baseline yaw %.1f pitch %.1f", baselineYaw, baselinePitch))
            }
            return
        }
        let relativeYaw = yaw - baselineYaw
        let relativePitch = pitch - baselinePitch
        guard coverageModel.record(yaw: relativeYaw, pitch: relativePitch) else { return }
        bins = coverageModel.filled
        target = coverageModel.target
        coverage = coverageModel.percent
        ScanLog.shared.add(String(format: "bin yaw %.0f pitch %.0f now %d/%d", relativeYaw, relativePitch,
                                  coverageModel.filledCount, HeadCoverage.binCount))
        if coverage >= HeadCoverage.finishPercent, !suggestFinish {
            suggestFinish = true
            ScanLog.shared.add("coverage \(coverage)% finish suggested")
        }
    }

    private func receiveObject(_ state: ScanPoseState, fusion: ScanFusion) {
        if gravityDown == nil { gravityDown = motion.downDirection(rearCamera: position == .back) }
        let isTracking = state.isTracking || state.lostFrames < 3
        if tracking != isTracking {
            tracking = isTracking
            ScanLog.shared.add(String(format: isTracking ? "tracking regained inl %.0f rms %.1fmm" : "tracking lost inl %.0f rms %.1fmm",
                                      state.last.x, state.last.y * 1000))
        }
        let offset = state.position - fusion.volumeCentre
        let metres = simd_length(offset)
        if distance == nil || abs((distance ?? 0) - metres) > 0.01 { distance = metres }
        guard state.isTracking else { return }

        let up = -(gravityDown ?? SIMD3(0, 1, 0))
        let flat = offset - up * simd_dot(offset, up)
        guard simd_length(flat) > 0.02 else { return }
        let reference = simd_normalize(azimuthReference - up * simd_dot(azimuthReference, up))
        let side = simd_cross(up, reference)
        let angle = atan2(simd_dot(flat, side), simd_dot(flat, reference))
        var index = Int((angle / (2 * .pi) * Float(Self.segmentCount)).rounded()) % Self.segmentCount
        if index < 0 { index += Self.segmentCount }
        if !segments[index] {
            segments[index] = true
            coverage = segments.filter { $0 }.count * 100 / Self.segmentCount
            ScanLog.shared.add("segment \(index) now \(segments.filter { $0 }.count)/\(Self.segmentCount)")
        }
    }

    private func publishDiagnostics(_ state: ScanPoseState) {
        let now = CACurrentMediaTime()
        guard now - lastDiagnostics >= Self.diagnosticsInterval else { return }
        lastDiagnostics = now
        let head = activeMode == .head
        let poseOK = head ? faceVisible : (state.isTracking || state.lostFrames < 3)
        let filled = head ? coverageModel.filledCount : segments.filter { $0 }.count
        let total = head ? HeadCoverage.binCount : Self.segmentCount
        let rate = Int((engine?.depthHz ?? 0).rounded())
        let loops = keyframes.loopSummary
        let line = String(format: "SCAN %@ pose %@ icp %.1fmm inl %d%% bins %d/%d depth %dHz loops %d err %.1fcm", activeMode.logName,
                          poseOK ? "ok" : "lost", state.last.y * 1000, Int((state.last.w * 100).rounded()), filled, total, rate,
                          loops.count, loops.driftMetres * 100)
        ScanDiagnostics.publish(line)
        if now - lastSummary >= Self.summaryInterval {
            lastSummary = now
            ScanLog.shared.add(line)
        }
    }

    private func show(failure text: String) {
        failure = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.failure == text { self?.failure = nil }
        }
    }

    private func teardown() {
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        thermalObserver = nil
        motion.stop()
        engine?.setScanCapture(false)
        fusion?.end()
        startHint = nil
        notice = nil
        loopClosed = nil
        ScanDiagnostics.clear()
        if activeMode == .head {
            faceSession.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.cameraReturnDelay) { [weak self] in
                self?.onCameraRelease?(false)
            }
        } else {
            onCaptureLock?(false)
        }
    }

    func cancel() {
        guard phase != .idle else { return }
        ScanLog.shared.add("scan cancelled")
        keyframes.discard()
        teardown()
        fusion?.release()
        phase = .idle
        onActiveChange?(false)
    }

    func stop() {
        guard phase == .scanning, let fusion else { return }
        ScanLog.shared.add("scan stop frames \(encodedFrames) coverage \(coverage)%")
        phase = .finishing
        teardown()
        let gravity = gravityDown
        let voxel = fusion.voxelSize
        let frames = encodedFrames
        let sensor = DepthSensor(position: position)
        let headSpace = activeMode == .head
        var capturedKeyframes = keyframes.finish()
        let archived = keyframes.archivedFrames()
        ScanLog.shared.add("keyframes \(capturedKeyframes.count) depth frames \(archived.count)")
        textureProgress = nil
        finishingNote = nil
        let maskFor = replayMask(fusion)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            if frames >= 8, archived.count >= 8 {
                capturedKeyframes = Self.alignAndRefuse(fusion, archived: archived, keyframes: capturedKeyframes, sensor: sensor,
                                                        mask: maskFor) { note in DispatchQueue.main.async { self?.finishingNote = note } }
            }
            guard frames >= 8, let raw = fusion.extractMesh(),
                  let processed = ScanMeshProcessor.process(raw, gravityDown: gravity, voxelSize: voxel, headSpace: headSpace) else {
                DispatchQueue.main.async { self?.finish(record: nil, message: "Not enough surface captured. Try again and move more slowly") }
                return
            }
            DispatchQueue.main.async { self?.finishingNote = nil }
            let mesh = processed.mesh
            var texture: ScanTexturedModel?
            var keyframeSet: ScanKeyframeSet?
            if capturedKeyframes.count >= ScanTexturing.minimumKeyframes {
                let set = ScanKeyframeSet(keyframes: capturedKeyframes, volumeToModel: processed.volumeToModel)
                keyframeSet = set
                DispatchQueue.main.async { self?.textureProgress = 0 }
                texture = ScanTexturing.build(mesh: mesh, set: set) { value in
                    DispatchQueue.main.async { self?.textureProgress = value }
                }
            }
            let builtTexture = texture
            let storedKeyframes = keyframeSet
            DispatchQueue.main.async {
                let thumbnail = ScanSceneBundle(mesh: mesh, texture: builtTexture).snapshot(size: CGSize(width: 512, height: 512))
                DispatchQueue.global(qos: .userInteractive).async {
                    let record = try? ScanStore.shared.saveModel(mesh, texture: builtTexture, keyframes: storedKeyframes,
                                                                 thumbnail: thumbnail, sensor: sensor)
                    DispatchQueue.main.async { self?.finish(record: record, message: "The scan could not be saved") }
                }
            }
        }
    }

    private func finish(record: ScanRecord?, message: String) {
        fusion?.release()
        phase = .idle
        textureProgress = nil
        finishingNote = nil
        onActiveChange?(false)
        ScanLog.shared.add(record == nil ? "scan failed: \(message)" : "scan saved")
        logCount = ScanLog.shared.count
        if let record {
            finished = record
        } else {
            show(failure: message)
        }
    }

    private func replayMask(_ fusion: ScanFusion) -> (simd_float4x4) -> ScanMask {
        if activeMode == .head {
            let region = preset.headRegion
            return { pose in
                ScanMask.ellipsoid(cameraToVolume: pose, centre: region.centre, sideways: region.sideways, up: region.up,
                                   down: region.down, depth: region.depth, farthest: pose.inverse.columns.3.z + region.depthMargin)
            }
        }
        let moving = activeMode == .orbit
        let half = fusion.volumeSize / 2
        let centre = fusion.volumeCentre
        return { _ in
            ScanMask.box(cameraToVolume: matrix_identity_float4x4, centre: centre, half: moving ? half + 0.03 : half, followsCamera: moving)
        }
    }

    private static func alignAndRefuse(_ fusion: ScanFusion, archived: [ScanDepthFrame], keyframes: [ScanKeyframe], sensor: DepthSensor,
                                       mask: (simd_float4x4) -> ScanMask, note: (String) -> Void) -> [ScanKeyframe] {
        note("Aligning scan\u{2026}")
        let started = CACurrentMediaTime()
        guard let graph = ScanPoseGraph.optimise(archived) else {
            ScanLog.shared.add("pose graph found no loop constraints")
            return keyframes
        }
        ScanLog.shared.add(String(format: "pose graph %d frames %d loop edges, loop error %.1f to %.1fmm, correction max %.1fcm %.1fdeg mean %.1fcm %.1fdeg %.1fs",
                                  archived.count, graph.loopEdges, graph.loopErrorBefore * 1000, graph.loopErrorAfter * 1000,
                                  graph.maxShift * 100, graph.maxTurnDegrees, graph.meanShift * 100, graph.meanTurnDegrees,
                                  CACurrentMediaTime() - started))
        guard graph.needsReintegration else {
            ScanLog.shared.add("correction is small, volume kept")
            return keyframes
        }
        note("Refining alignment\u{2026}")
        var colours: [Int: Data] = [:]
        for keyframe in keyframes where keyframe.serial >= 0 { colours[keyframe.serial] = keyframe.jpeg }
        let frames = (0..<archived.count).map { ScanReplayFrame(frame: archived[$0], pose: graph.poses[$0], colour: colours[archived[$0].serial]) }
        let used = fusion.replay(frames, sensor: sensor, mask: mask) { value in note("Refining alignment\u{2026} \(Int((value * 100).rounded()))%") }
        ScanLog.shared.add("re-fused \(used) of \(frames.count) frames")
        guard used >= frames.count / 2 else { return keyframes }
        var corrected: [Int: simd_float4x4] = [:]
        for index in 0..<archived.count { corrected[archived[index].serial] = graph.poses[index].inverse }
        return keyframes.map { keyframe in
            var updated = keyframe
            if let pose = corrected[keyframe.serial] { updated.volumeToCamera = pose }
            return updated
        }
    }
}