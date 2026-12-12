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
}

final class ScanSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case scanning
        case finishing
    }

    static let segmentCount = 16

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var segments = [Bool](repeating: false, count: ScanSession.segmentCount)
    @Published private(set) var coverage = 0
    @Published private(set) var distance: Float?
    @Published private(set) var tracking = true
    @Published private(set) var startHint: String?
    @Published private(set) var notice: String?
    @Published private(set) var failure: String?
    @Published private(set) var reducedDetail = false
    @Published var preset: ScanPreset = .face
    @Published var finished: ScanRecord?

    var onActiveChange: ((Bool) -> Void)?
    var isScanning: Bool { phase == .scanning }
    var selfScan: Bool { position == .front }

    private let engine: NightVisionEngine?
    private let fusion: ScanFusion?
    private let motion = ScanMotion()
    private var preview: ScanPreview?
    private var position = CameraPosition.front
    private var gravityDown: SIMD3<Float>?
    private var azimuthReference = SIMD3<Float>(0, 0, -1)
    private var frameCount = 0
    private var encodedFrames = 0
    private var startTime = 0.0
    private var thermalObserver: NSObjectProtocol?
    private var hintToken = 0

    init(engine: NightVisionEngine?) {
        self.engine = engine
        fusion = engine.flatMap { ScanFusion(device: $0.device) }
        fusion?.onFrame = { [weak self] state in
            DispatchQueue.main.async { self?.receive(state) }
        }
    }

    var isSupported: Bool { fusion != nil }

    var guidance: String {
        if !tracking { return "Tracking lost: move back slowly" }
        return selfScan ? "Turn your head slowly" : "Move around the object slowly"
    }

    var elapsed: Double { startTime > 0 ? CACurrentMediaTime() - startTime : 0 }

    func start(position: CameraPosition) {
        guard phase == .idle, let engine, let fusion else { return }
        guard engine.snapshot() != nil else {
            show(failure: "Depth is not ready yet")
            return
        }
        self.position = position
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
        let thermal = ProcessInfo.processInfo.thermalState
        let reduced = thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let setup = ScanVolumeSetup(origin: centre - SIMD3(repeating: size / 2), size: size,
                                    resolution: reduced ? 128 : 256, maxWeight: 64, truncationVoxels: 5)
        guard fusion.begin(setup) else {
            show(failure: "Scanning could not start")
            return
        }
        motion.start()
        gravityDown = nil
        let horizontal = -centre
        azimuthReference = simd_length(SIMD2(horizontal.x, horizontal.z)) > 0.01 ? simd_normalize(horizontal) : SIMD3(0, 0, -1)
        segments = [Bool](repeating: false, count: Self.segmentCount)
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
        showStartHint()
        observeThermal()
    }

    private func showStartHint() {
        hintToken += 1
        let token = hintToken
        startHint = position == .front
            ? "Works best 0.2 to 1 m away. Great for faces, hands, shoes and small objects."
            : "Works best 0.3 to 3 m away. Move around the object slowly."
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
            if reducedDetail { notice = "Reduced detail to keep the phone cool" }
        }
    }

    func encodeFrame(into commands: MTLCommandBuffer) {
        guard phase == .scanning, let fusion, let engine, let input = engine.takeScanInput() else { return }
        let guess = motion.rotationGuess(rearCamera: position == .back)
        frameCount += 1
        let integrating = !reducedDetail || frameCount % 2 == 0
        if fusion.encode(input, guess: guess, integrating: integrating, fillHoles: true, into: commands) {
            encodedFrames += 1
        }
    }

    func drawPreview(_ encoder: MTLRenderCommandEncoder, size: CGSize, focal: Float, scale: Float, yaw: Float, pitch: Float) {
        guard phase == .scanning, let fusion, let engine else { return }
        if preview == nil { preview = ScanPreview(device: engine.device, colourFormat: .bgra8Unorm) }
        preview?.draw(encoder, fusion: fusion, size: size, focal: focal, scale: scale, yaw: yaw, pitch: pitch,
                      mirrored: fusion.lastDisplayMirrored, tint: SIMD4(0.36, 0.86, 1.0, 0))
    }

    private func receive(_ state: ScanPoseState) {
        guard phase == .scanning, let fusion else { return }
        if gravityDown == nil { gravityDown = motion.downDirection(rearCamera: position == .back) }
        let isTracking = state.isTracking || state.lostFrames < 3
        if tracking != isTracking { tracking = isTracking }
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
    }

    func cancel() {
        guard phase != .idle else { return }
        teardown()
        fusion?.release()
        phase = .idle
        onActiveChange?(false)
    }

    func stop() {
        guard phase == .scanning, let fusion else { return }
        phase = .finishing
        teardown()
        let gravity = gravityDown
        let voxel = fusion.voxelSize
        let frames = encodedFrames
        let sensor = DepthSensor(position: position)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard frames >= 8, let raw = fusion.extractMesh(),
                  let mesh = ScanMeshProcessor.process(raw, gravityDown: gravity, voxelSize: voxel) else {
                DispatchQueue.main.async { self?.finish(record: nil, message: "Not enough surface captured. Try again and move more slowly") }
                return
            }
            DispatchQueue.main.async {
                let thumbnail = ScanSceneBundle(mesh: mesh).snapshot(size: CGSize(width: 512, height: 512))
                DispatchQueue.global(qos: .userInitiated).async {
                    let record = try? ScanStore.shared.saveModel(mesh, thumbnail: thumbnail, sensor: sensor)
                    DispatchQueue.main.async { self?.finish(record: record, message: "The scan could not be saved") }
                }
            }
        }
    }

    private func finish(record: ScanRecord?, message: String) {
        fusion?.release()
        phase = .idle
        onActiveChange?(false)
        if let record {
            finished = record
        } else {
            show(failure: message)
        }
    }
}
