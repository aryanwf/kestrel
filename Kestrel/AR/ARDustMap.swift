import ARKit
import Metal
import QuartzCore
import simd

final class ARDustMap {
    static let capacity = 100_000
    private static let voxel: Float = 0.04
    private static let maxNewPerFrame = 700
    private static let sweepInterval = 0.5
    private static let pointStride = 2

    let buffer: MTLBuffer
    let epoch: Double

    private let storage: UnsafeMutablePointer<SIMD4<Float>>
    private var index: [UInt64: Int32] = [:]
    private var keys = [UInt64](repeating: 0, count: ARDustMap.capacity)
    private var freeSlots: [Int32] = []
    private var nextSlot = 0
    private var lastSweep = 0.0
    private let lock = NSLock()
    private let mutation = NSLock()
    private var highWaterValue = 0
    private var liveValue = 0

    init?(device: MTLDevice) {
        let length = Self.capacity * Self.pointStride * MemoryLayout<SIMD4<Float>>.stride
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else { return nil }
        memset(buffer.contents(), 0, length)
        self.buffer = buffer
        storage = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: Self.capacity * Self.pointStride)
        epoch = CACurrentMediaTime()
        index.reserveCapacity(Self.capacity + Self.capacity / 4)
        freeSlots.reserveCapacity(Self.capacity)
    }

    var highWater: Int {
        lock.lock()
        defer { lock.unlock() }
        return highWaterValue
    }

    var liveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return liveValue
    }

    func time(at now: Double) -> Float {
        Float(now - epoch)
    }

    func reset() {
        mutation.lock()
        memset(buffer.contents(), 0, buffer.length)
        index.removeAll(keepingCapacity: true)
        freeSlots.removeAll(keepingCapacity: true)
        nextSlot = 0
        publish()
        mutation.unlock()
    }

    func ingest(_ cloud: ARPointCloud, now: Double) {
        mutation.lock()
        defer { mutation.unlock() }
        let t = time(at: now)
        var added = 0
        for point in cloud.points {
            let key = Self.key(point)
            if let slot = index[key] {
                refresh(slot: Int(slot), point: point, time: t)
            } else if added < Self.maxNewPerFrame, let slot = allocate() {
                let base = Int(slot) * Self.pointStride
                storage[base] = SIMD4(point, t)
                storage[base + 1] = SIMD4(t, 0.12, Self.seed(key), 1)
                index[key] = slot
                keys[Int(slot)] = key
                added += 1
            }
        }
        if now - lastSweep > Self.sweepInterval {
            lastSweep = now
            sweep(time: t)
        }
        publish()
    }

    private func refresh(slot: Int, point: SIMD3<Float>, time t: Float) {
        let base = slot * Self.pointStride
        var position = storage[base]
        var state = storage[base + 1]
        let gap = t - state.x
        let ease: Float = 0.15
        position.x += (point.x - position.x) * ease
        position.y += (point.y - position.y) * ease
        position.z += (point.z - position.z) * ease
        state.y = min(1, state.y + (gap < 0.2 ? gap * 0.25 : 0.2))
        state.x = t
        storage[base] = position
        storage[base + 1] = state
    }

    private func allocate() -> Int32? {
        if let slot = freeSlots.popLast() { return slot }
        guard nextSlot < Self.capacity else { return nil }
        defer { nextSlot += 1 }
        return Int32(nextSlot)
    }

    private func sweep(time t: Float) {
        var strictness: Float = 1
        for _ in 0..<3 {
            for slot in 0..<nextSlot {
                let base = slot * Self.pointStride
                let state = storage[base + 1]
                guard state.w > 0.5 else { continue }
                let end = Self.fadeEnd(confidence: state.y) * strictness
                if t - state.x > end { free(slot: slot) }
            }
            let live = nextSlot - freeSlots.count
            if live < Self.capacity * 9 / 10 { break }
            strictness *= 0.5
        }
    }

    private func free(slot: Int) {
        let base = slot * Self.pointStride
        storage[base + 1] = SIMD4<Float>(0, 0, 0, 0)
        index.removeValue(forKey: keys[slot])
        freeSlots.append(Int32(slot))
    }

    private func publish() {
        lock.lock()
        highWaterValue = nextSlot
        liveValue = nextSlot - freeSlots.count
        lock.unlock()
    }

    static func fadeEnd(confidence: Float) -> Float {
        7 + (80 - 7) * confidence
    }

    private static func key(_ point: SIMD3<Float>) -> UInt64 {
        let scale = 1 / voxel
        let offset: Int64 = 1_048_576
        let x = Int64((point.x * scale).rounded(.down)) + offset
        let y = Int64((point.y * scale).rounded(.down)) + offset
        let z = Int64((point.z * scale).rounded(.down)) + offset
        return UInt64(x & 0x1FFFFF) | UInt64(y & 0x1FFFFF) << 21 | UInt64(z & 0x1FFFFF) << 42
    }

    private static func seed(_ key: UInt64) -> Float {
        let mixed = (key &* 0x9E37_79B9_7F4A_7C15) >> 40
        return Float(mixed & 0xFFFF) / 65535
    }
}
