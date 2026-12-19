import ARKit
import UIKit

enum ARTrackingStatus: String {
    case starting
    case normal
    case tooFast
    case sparse
    case relocalizing

    init(_ state: ARCamera.TrackingState) {
        switch state {
        case .normal:
            self = .normal
        case .notAvailable:
            self = .starting
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: self = .tooFast
            case .insufficientFeatures: self = .sparse
            case .relocalizing: self = .relocalizing
            default: self = .starting
            }
        }
    }

    var isNormal: Bool { self == .normal }

    var hint: String? {
        switch self {
        case .normal: return nil
        case .tooFast: return "AR paused: moving too fast"
        default: return "Move slowly to start AR"
        }
    }

    var tag: String {
        switch self {
        case .starting: return "INIT"
        case .normal: return "NORMAL"
        case .tooFast: return "FAST"
        case .sparse: return "SPARSE"
        case .relocalizing: return "RELOC"
        }
    }
}

final class ARWorldState: @unchecked Sendable {
    private static let capacity = 16
    private static let fadeSeconds = 0.6

    private let lock = NSLock()
    private var poses = [ARPose?](repeating: nil, count: capacity)
    private var times = [Double](repeating: 0, count: capacity)
    private var head = 0
    private var count = 0
    private var status = ARTrackingStatus.starting
    private var orientationValue = UIInterfaceOrientation.portrait
    private var blend = 0.0
    private var blendTime = 0.0

    private var effectsValue = AREffects()
    private var pulseRequested = false

    func requestPulse() {
        lock.lock()
        pulseRequested = true
        lock.unlock()
    }

    func takePulse() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let requested = pulseRequested
        pulseRequested = false
        return requested
    }

    var effects: AREffects {
        get {
            lock.lock()
            defer { lock.unlock() }
            return effectsValue
        }
        set {
            lock.lock()
            effectsValue = newValue
            lock.unlock()
        }
    }

    var orientation: UIInterfaceOrientation {
        lock.lock()
        defer { lock.unlock() }
        return orientationValue
    }

    func setOrientation(_ value: UIInterfaceOrientation) {
        lock.lock()
        orientationValue = value == .unknown ? .portrait : value
        lock.unlock()
    }

    var trackingStatus: ARTrackingStatus {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    func setStatus(_ value: ARTrackingStatus) {
        lock.lock()
        status = value
        lock.unlock()
    }

    func push(_ pose: ARPose, received: Double) {
        lock.lock()
        poses[head] = pose
        times[head] = received
        head = (head + 1) % Self.capacity
        count = min(count + 1, Self.capacity)
        lock.unlock()
    }

    func latest() -> ARPose? {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0 else { return nil }
        return poses[(head + Self.capacity - 1) % Self.capacity]
    }

    func pose(near time: Double) -> ARPose? {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0 else { return nil }
        var oldest: ARPose?
        for step in 1...count {
            let index = (head + Self.capacity - step) % Self.capacity
            oldest = poses[index]
            if times[index] <= time + 0.003 { return poses[index] }
        }
        return oldest
    }

    func worldBlend(now: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let dt = blendTime > 0 ? min(max(now - blendTime, 0), 0.1) : 0
        blendTime = now
        let target = status.isNormal && count > 0 ? 1.0 : 0.0
        let step = dt / Self.fadeSeconds
        blend = target > blend ? min(target, blend + step) : max(target, blend - step)
        return blend
    }

    func reset() {
        lock.lock()
        poses = [ARPose?](repeating: nil, count: Self.capacity)
        head = 0
        count = 0
        status = .starting
        blend = 0
        blendTime = 0
        lock.unlock()
    }
}
