import Metal
import QuartzCore
import simd

final class StabilisedView {
    static let farMetres: Float = 1.5
    static let hideLiveBelow: Float = 1.4

    private static let volumeSize: Float = 1.8
    private static let centreDepth: Float = 0.95
    private static let resetLostFrames = 6
    private static let resetDistance: Float = 0.7
    private static let resetAngle: Float = 0.7

    private let engine: NightVisionEngine
    private let fusion: ScanFusion?
    private let motion = ScanMotion()
    private let lock = NSLock()
    private var latest = ScanPoseState.identity
    private var running = false
    private var rear = false
    private var reducedDetail = false
    private var frameCount = 0
    private var preview: ScanPreview?

    init(engine: NightVisionEngine) {
        self.engine = engine
        fusion = ScanFusion(device: engine.device)
        fusion?.onFrame = { [weak self] state, _ in
            self?.lock.lock()
            self?.latest = state
            self?.lock.unlock()
        }
    }

    var isRunning: Bool { running }

    func update(enabled: Bool, rearCamera: Bool) {
        let thermal = ProcessInfo.processInfo.thermalState
        let allowed = enabled && fusion != nil && thermal != .critical
        if !allowed {
            if running { stop() }
            return
        }
        if running, rear != rearCamera { stop() }
        if !running {
            start(rearCamera: rearCamera, reduced: thermal == .serious)
        } else if thermal == .serious, !reducedDetail {
            reducedDetail = true
        } else if shouldReset() {
            _ = begin()
        }
    }

    private func start(rearCamera: Bool, reduced: Bool) {
        rear = rearCamera
        reducedDetail = reduced
        guard begin() else { return }
        motion.start()
        engine.setStabiliseCapture(true)
        running = true
    }

    private func begin() -> Bool {
        guard let fusion else { return false }
        let size = Self.volumeSize
        let setup = ScanVolumeSetup(origin: SIMD3(-size / 2, -size / 2, Self.centreDepth - size / 2), size: size,
                                    resolution: reducedDetail ? 112 : 160, maxWeight: 10, truncationVoxels: 3)
        frameCount = 0
        lock.lock()
        latest = ScanPoseState.identity
        lock.unlock()
        return fusion.begin(setup)
    }

    private func stop() {
        running = false
        engine.setStabiliseCapture(false)
        motion.stop()
        fusion?.end()
        fusion?.release()
    }

    private func shouldReset() -> Bool {
        lock.lock()
        let state = latest
        lock.unlock()
        if state.lostFrames >= Self.resetLostFrames { return true }
        if simd_length(state.position) > Self.resetDistance { return true }
        let pose = state.camToWorld
        let trace = pose.columns.0.x + pose.columns.1.y + pose.columns.2.z
        return acos(min(1, max(-1, (trace - 1) / 2))) > Self.resetAngle
    }

    func encodeFrame(into commands: MTLCommandBuffer) {
        guard running, let fusion, let input = engine.takeStabiliseInput() else { return }
        let guess = motion.rotationGuess(rearCamera: rear)
        frameCount += 1
        fusion.encode(input, guess: guess, integrating: !reducedDetail || frameCount % 2 == 0, fillHoles: true, into: commands)
    }

    func draw(_ encoder: MTLRenderCommandEncoder, size: CGSize, focal: Float, scale: Float, yaw: Float, pitch: Float,
              stops: [SIMD4<Float>], colourRange: SIMD2<Float>, pivot: Float) {
        guard running, let fusion else { return }
        if preview == nil { preview = ScanPreview(device: engine.device, colourFormat: .bgra8Unorm) }
        preview?.draw(encoder, fusion: fusion, size: size, focal: focal, scale: scale, yaw: yaw, pitch: pitch,
                      mirrored: fusion.lastDisplayMirrored, tint: SIMD4(0.36, 0.86, 1.0, 0),
                      palette: (stops, colourRange), pivot: pivot)
    }
}
