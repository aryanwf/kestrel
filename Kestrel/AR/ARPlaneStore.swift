import ARKit
import Metal
import QuartzCore
import simd

struct ARPlaneVertex {
    var local: SIMD2<Float>
    var edge: Float
    var height: Float
}

struct ARPlaneDraw {
    var model: simd_float4x4
    var centre: SIMD2<Float>
    var birth: Float
    var vertical: Float
    var offset: Int
    var vertexCount: Int
}

final class ARPlaneStore {
    static let maxPlanes = 32
    static let maxVertices = 240
    private static let rebuildInterval = 0.25
    private static let regions = 2

    private struct Slot {
        var identifier = UUID()
        var model = matrix_identity_float4x4
        var centre = SIMD2<Float>(0, 0)
        var birth: Float = 0
        var vertical: Float = 0
        var vertexCount = 0
        var region = 0
        var active = false
        var lastBuild = 0.0
    }

    let buffer: MTLBuffer

    private let epoch: Double
    private let storage: UnsafeMutablePointer<ARPlaneVertex>
    private let lock = NSLock()
    private var slots = [Slot](repeating: Slot(), count: ARPlaneStore.maxPlanes)
    private var slotOf: [UUID: Int] = [:]

    init?(device: MTLDevice, epoch: Double) {
        let count = Self.maxPlanes * Self.regions * Self.maxVertices
        guard let buffer = device.makeBuffer(length: count * MemoryLayout<ARPlaneVertex>.stride, options: .storageModeShared) else { return nil }
        memset(buffer.contents(), 0, buffer.length)
        self.buffer = buffer
        self.epoch = epoch
        storage = buffer.contents().bindMemory(to: ARPlaneVertex.self, capacity: count)
        slotOf.reserveCapacity(Self.maxPlanes * 2)
    }

    func reset() {
        lock.lock()
        for index in slots.indices { slots[index].active = false }
        slotOf.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func add(_ anchors: [ARAnchor], now: Double) {
        for case let plane as ARPlaneAnchor in anchors { upsert(plane, now: now, isNew: true) }
    }

    func update(_ anchors: [ARAnchor], now: Double) {
        for case let plane as ARPlaneAnchor in anchors { upsert(plane, now: now, isNew: false) }
    }

    func remove(_ anchors: [ARAnchor]) {
        lock.lock()
        for anchor in anchors {
            guard let slot = slotOf.removeValue(forKey: anchor.identifier) else { continue }
            slots[slot].active = false
        }
        lock.unlock()
    }

    func collect(into draws: inout [ARPlaneDraw]) {
        draws.removeAll(keepingCapacity: true)
        lock.lock()
        for (index, slot) in slots.enumerated() where slot.active && slot.vertexCount >= 3 {
            let offset = (index * Self.regions + slot.region) * Self.maxVertices
            draws.append(ARPlaneDraw(model: slot.model, centre: slot.centre, birth: slot.birth, vertical: slot.vertical,
                                     offset: offset, vertexCount: slot.vertexCount))
        }
        lock.unlock()
    }

    private func upsert(_ plane: ARPlaneAnchor, now: Double, isNew: Bool) {
        lock.lock()
        var index = slotOf[plane.identifier]
        if index == nil {
            index = slots.firstIndex { !$0.active }
            if let free = index {
                slotOf[plane.identifier] = free
                slots[free] = Slot()
                slots[free].identifier = plane.identifier
                slots[free].birth = Float(now - epoch)
                slots[free].active = true
            }
        }
        guard let slot = index else {
            lock.unlock()
            return
        }
        slots[slot].model = plane.transform
        slots[slot].centre = SIMD2(plane.center.x, plane.center.z)
        slots[slot].vertical = plane.alignment == .vertical ? 1 : 0
        let due = now - slots[slot].lastBuild >= Self.rebuildInterval
        let region = (slots[slot].region + 1) % Self.regions
        lock.unlock()
        guard due || isNew else { return }

        let count = build(plane.geometry.boundaryVertices, slot: slot, region: region)
        lock.lock()
        if slots[slot].active, slots[slot].identifier == plane.identifier, count >= 3 {
            slots[slot].vertexCount = count
            slots[slot].region = region
            slots[slot].lastBuild = now
        }
        lock.unlock()
    }

    private func build(_ boundary: [SIMD3<Float>], slot: Int, region: Int) -> Int {
        guard boundary.count >= 3 else { return 0 }
        let step = max(1, Int((Double(boundary.count) / Double(Self.maxVertices / 3)).rounded(.up)))
        var sampled = 0
        var centroid = SIMD2<Float>(0, 0)
        var cursor = 0
        while cursor < boundary.count {
            centroid += SIMD2(boundary[cursor].x, boundary[cursor].z)
            sampled += 1
            cursor += step
        }
        guard sampled >= 3 else { return 0 }
        centroid /= Float(sampled)

        let base = (slot * Self.regions + region) * Self.maxVertices
        var written = 0
        for i in 0..<sampled {
            let a = boundary[i * step]
            let b = boundary[((i + 1) % sampled) * step]
            let pa = SIMD2(a.x, a.z)
            let pb = SIMD2(b.x, b.z)
            let edge = pb - pa
            let length = simd_length(edge)
            guard length > 1e-4 else { continue }
            let offset = centroid - pa
            let height = abs(offset.x * edge.y - offset.y * edge.x) / length
            storage[base + written] = ARPlaneVertex(local: centroid, edge: 0, height: height)
            storage[base + written + 1] = ARPlaneVertex(local: pa, edge: 1, height: height)
            storage[base + written + 2] = ARPlaneVertex(local: pb, edge: 1, height: height)
            written += 3
        }
        return written
    }
}
