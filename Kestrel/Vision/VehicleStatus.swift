import Foundation
import CoreGraphics

/// What a vehicle track is doing, as best we can tell.
enum VehicleStatus: String {
    case unknown
    case parked
    case stopped
    case moving

    /// Short uppercase text for the HUD.
    var label: String {
        switch self {
        case .unknown: return "UNKNOWN"
        case .parked: return "PARKED"
        case .stopped: return "STOPPED"
        case .moving: return "MOVING"
        }
    }
}

/// Per-track memory for status estimation. Analysis queue only.
struct StatusMemory {
    var samples: [(t: Double, cx: Double, cy: Double, w: Double)] = []
    var everMoving = false
    var movingSince: Double?
    var candidate: VehicleStatus?
    var candidateSince = 0.0
}

/// Combines box motion and range trend with our own GPS speed. Conservative, with hysteresis.
enum StatusEstimator {
    private static let window = 1.5
    private static let hold = 0.6

    static func update(_ s: TrackState, time: Double, frameSize: CGSize, egoSpeed: Double?) {
        guard s.track.category == .veh else { return }
        var m = s.statusMemory
        defer { s.statusMemory = m }

        let r = s.track.rect
        if let last = m.samples.last, time - last.t > 1.0 { m.samples.removeAll() }
        m.samples.append((time, Double(r.midX * frameSize.width), Double(r.midY * frameSize.height), Double(r.width * frameSize.width)))
        m.samples.removeAll { time - $0.t > window + 0.5 }

        // nil = no clear evidence, true = moving, false = not moving.
        var moving: Bool?
        if let ego = egoSpeed, ego >= 2 {
            // Vehicle speed along our axis is roughly ego - closing. Near zero means it is standing still.
            if let closing = s.track.closingMps {
                let v = abs(ego - closing)
                let threshold = max(2.0, 0.3 * ego)
                if v > threshold { moving = true } else if v < threshold * 0.6 { moving = false }
            }
        } else if egoSpeed == nil || egoSpeed! < 0.7 {
            if let first = m.samples.first, let last = m.samples.last, last.t - first.t >= window, last.w > 8 {
                var disp = 0.0
                for p in m.samples { disp = max(disp, hypot(p.cx - last.cx, p.cy - last.cy)) }
                disp /= last.w
                let size = abs(log(max(last.w, 1) / max(first.w, 1)))
                let closing = abs(s.track.closingMps ?? 0)
                if disp > 0.15 || size > 0.1 || closing > 1.0 {
                    moving = true
                } else if egoSpeed != nil, disp < 0.06, size < 0.04, closing < 0.5 {
                    moving = false
                }
            }
        }

        if s.track.status == .moving {
            if let since = m.movingSince {
                if time - since >= 2 { m.everMoving = true }
            } else {
                m.movingSince = time
            }
        } else {
            m.movingSince = nil
        }

        let desired: VehicleStatus?
        switch moving {
        case .some(true): desired = .moving
        case .some(false): desired = m.everMoving ? .stopped : .parked
        case .none: desired = nil
        }
        guard let desired, desired != s.track.status else {
            m.candidate = nil
            return
        }
        if m.candidate != desired {
            m.candidate = desired
            m.candidateSince = time
        } else if time - m.candidateSince >= hold {
            s.track.status = desired
            m.candidate = nil
        }
    }
}
