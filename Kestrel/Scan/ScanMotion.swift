import CoreMotion
import simd

final class ScanMotion {
    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var accumulated = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var reference = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var lastTimestamp = 0.0
    private var latestGravity = SIMD3<Float>(0, -1, 0)
    private var hasGravity = false

    init() {
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        queue.name = "kestrel.scan.motion"
    }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        lock.lock()
        accumulated = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        reference = accumulated
        lastTimestamp = 0
        hasGravity = false
        lock.unlock()
        manager.deviceMotionUpdateInterval = 1.0 / 100
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let motion else { return }
            self?.ingest(motion)
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }

    private func ingest(_ motion: CMDeviceMotion) {
        lock.lock()
        defer { lock.unlock() }
        latestGravity = SIMD3(Float(motion.gravity.x), Float(motion.gravity.y), Float(motion.gravity.z))
        hasGravity = true
        let time = motion.timestamp
        defer { lastTimestamp = time }
        guard lastTimestamp > 0 else { return }
        let step = time - lastTimestamp
        guard step > 0, step < 0.1 else { return }
        let rate = SIMD3(Float(motion.rotationRate.x), Float(motion.rotationRate.y), Float(motion.rotationRate.z))
        let speed = simd_length(rate)
        guard speed > 1e-6 else { return }
        let rotation = simd_quatf(angle: speed * Float(step), axis: rate / speed)
        accumulated = simd_normalize(accumulated * rotation)
    }

    func rotationGuess(rearCamera: Bool) -> simd_float4x4 {
        lock.lock()
        let now = accumulated
        let delta = reference.inverse * now
        reference = now
        lock.unlock()
        guard rearCamera else { return matrix_identity_float4x4 }
        let vector = delta.imag
        let inCamera = simd_quatf(ix: vector.x, iy: -vector.y, iz: -vector.z, r: delta.real)
        return simd_float4x4(inCamera)
    }

    func downDirection(rearCamera: Bool) -> SIMD3<Float>? {
        lock.lock()
        defer { lock.unlock() }
        guard hasGravity else { return nil }
        let g = latestGravity
        let down = rearCamera ? SIMD3(g.x, -g.y, -g.z) : SIMD3(-g.x, -g.y, g.z)
        return simd_normalize(down)
    }
}
