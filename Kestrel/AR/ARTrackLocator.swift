import ARKit
import QuartzCore
import simd

final class ARTrackLocator: @unchecked Sendable {
    struct Placement {
        let rect: CGRect
        let distance: Float
    }

    private struct Anchor {
        var position: SIMD3<Float>
        var measured: SIMD3<Float>
        var velocity: SIMD3<Float>
        var width: Float
        var height: Float
        var distance: Float
        var rectTime: Double
        var lastSeen: Double
    }

    private struct Measurement {
        let centre: SIMD3<Float>
        let width: Float
        let height: Float
        let distance: Float
    }

    private static let maxQueued = 2
    private static let minVelocity: Float = 1.2
    private static let maxVelocity: Float = 60
    private static let staleSeconds = 0.6
    private static let dropSeconds = 2.0

    private let session: ARSession
    private let world: ARWorldState
    private let queue = DispatchQueue(label: "kestrel.ar.locator", qos: .userInitiated)
    private let lock = NSLock()
    private var anchors: [Int: Anchor] = [:]
    private var queued = 0

    init(session: ARSession, world: ARWorldState) {
        self.session = session
        self.world = world
    }

    func reset() {
        lock.lock()
        anchors.removeAll()
        lock.unlock()
    }

    func update(tracks: [Track]) {
        lock.lock()
        guard queued < Self.maxQueued else {
            lock.unlock()
            return
        }
        queued += 1
        lock.unlock()
        queue.async { [self] in
            defer {
                lock.lock()
                queued -= 1
                lock.unlock()
            }
            refresh(tracks)
        }
    }

    func placement(of id: Int, pose: ARPose, now: Double) -> Placement? {
        lock.lock()
        let anchor = anchors[id]
        lock.unlock()
        guard let anchor, now - anchor.lastSeen < Self.staleSeconds else { return nil }

        let speed = simd_length(anchor.velocity)
        let ahead = Float(min(max(now - 0.03 - anchor.rectTime, 0), 0.15))
        let position = speed > Self.minVelocity ? anchor.position + anchor.velocity * ahead : anchor.position
        guard let projected = pose.project(position) else { return nil }

        let focal = pose.uprightFocal
        let width = anchor.width * focal / projected.depth / Float(pose.uprightSize.width)
        let height = anchor.height * focal / projected.depth / Float(pose.uprightSize.height)
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let rect = CGRect(x: projected.point.x - CGFloat(width) / 2, y: projected.point.y - CGFloat(height) / 2,
                          width: CGFloat(width), height: CGFloat(height))
        return Placement(rect: rect, distance: simd_length(position - pose.position))
    }

    func distance(of id: Int) -> Float? {
        lock.lock()
        defer { lock.unlock() }
        guard let anchor = anchors[id], CACurrentMediaTime() - anchor.lastSeen < Self.staleSeconds else { return nil }
        return anchor.distance
    }

    private func refresh(_ tracks: [Track]) {
        let now = CACurrentMediaTime()
        for track in tracks where track.misses == 0 && track.displayable {
            lock.lock()
            let known = anchors[track.id]
            lock.unlock()
            if known?.rectTime == track.rectTime { continue }
            guard let pose = world.pose(near: track.rectTime), let measurement = measure(track, pose: pose) else { continue }
            let merged = merge(known, measurement, rectTime: track.rectTime, now: now)
            lock.lock()
            anchors[track.id] = merged
            lock.unlock()
        }
        lock.lock()
        anchors = anchors.filter { now - $0.value.lastSeen < Self.dropSeconds }
        lock.unlock()
    }

    private static func standsOnGround(_ category: TrackCategory) -> Bool {
        switch category {
        case .veh, .ped, .cyc, .anm: return true
        default: return false
        }
    }

    private func measure(_ track: Track, pose: ARPose) -> Measurement? {
        let rect = track.rect
        guard rect.width > 0, rect.height > 0 else { return nil }
        let focal = pose.uprightFocal
        guard focal > 1 else { return nil }
        let range = track.rangeStable ? track.rangeM.map { Float($0) } : nil
        let bottom = CGPoint(x: rect.midX, y: rect.maxY - rect.height * 0.04)
        let middle = CGPoint(x: rect.midX, y: rect.midY)
        let pixelWidth = Float(rect.width * pose.uprightSize.width)
        let pixelHeight = Float(rect.height * pose.uprightSize.height)

        func plausible(_ depth: Float) -> Bool {
            guard depth > 0.4, depth < 150 else { return false }
            guard let range else { return true }
            let ratio = depth / max(range, 0.1)
            return ratio > 0.4 && ratio < 2.5
        }

        if Self.standsOnGround(track.category), let hit = raycast(pose.ray(through: bottom), alignment: .horizontal) {
            let depth = pose.depth(of: hit)
            if plausible(depth) {
                let height = pixelHeight * depth / focal
                return Measurement(centre: hit + SIMD3(0, height / 2, 0), width: pixelWidth * depth / focal,
                                   height: height, distance: simd_length(hit - pose.position))
            }
        }
        if let hit = raycast(pose.ray(through: middle), alignment: .any) {
            let depth = pose.depth(of: hit)
            if plausible(depth) {
                return Measurement(centre: hit, width: pixelWidth * depth / focal, height: pixelHeight * depth / focal,
                                   distance: simd_length(hit - pose.position))
            }
        }
        if let range, plausible(range) {
            let centre = pose.point(through: middle, depth: range)
            return Measurement(centre: centre, width: pixelWidth * range / focal, height: pixelHeight * range / focal,
                               distance: simd_length(centre - pose.position))
        }
        return nil
    }

    private func raycast(_ ray: (origin: SIMD3<Float>, direction: SIMD3<Float>),
                         alignment: ARRaycastQuery.TargetAlignment) -> SIMD3<Float>? {
        let query = ARRaycastQuery(origin: ray.origin, direction: ray.direction, allowing: .estimatedPlane, alignment: alignment)
        guard let result = session.raycast(query).first else { return nil }
        let column = result.worldTransform.columns.3
        return SIMD3(column.x, column.y, column.z)
    }

    private func merge(_ old: Anchor?, _ new: Measurement, rectTime: Double, now: Double) -> Anchor {
        guard var anchor = old, now - anchor.lastSeen < Self.staleSeconds * 2 else {
            return Anchor(position: new.centre, measured: new.centre, velocity: .zero, width: new.width, height: new.height,
                          distance: new.distance, rectTime: rectTime, lastSeen: now)
        }
        let elapsed = Float(max(rectTime - anchor.rectTime, 0.001))
        var velocity = (new.centre - anchor.measured) / elapsed
        let speed = simd_length(velocity)
        if speed > Self.maxVelocity { velocity *= Self.maxVelocity / speed }

        let jump = simd_length(new.centre - anchor.position)
        let tolerance = 0.3 + 0.04 * new.distance
        let follow = min(1, 0.25 + 0.6 * min(1, jump / tolerance))
        anchor.position += (new.centre - anchor.position) * follow
        anchor.measured = new.centre
        anchor.velocity += (velocity - anchor.velocity) * 0.25
        anchor.width += (new.width - anchor.width) * 0.2
        anchor.height += (new.height - anchor.height) * 0.2
        anchor.distance += (new.distance - anchor.distance) * 0.3
        anchor.rectTime = rectTime
        anchor.lastSeen = now
        return anchor
    }
}
