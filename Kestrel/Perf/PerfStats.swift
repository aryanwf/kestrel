import Foundation
import os
import QuartzCore

enum PerfStage: Int, CaseIterable {
    case detector, plates, lock, motion, tracker, classifier, reranker, prints, hud

    var tag: String {
        switch self {
        case .detector: return "DET"
        case .plates: return "PLT"
        case .lock: return "LCK"
        case .motion: return "MOT"
        case .tracker: return "TRK"
        case .classifier: return "CLS"
        case .reranker: return "RRK"
        case .prints: return "PRT"
        case .hud: return "HUD"
        }
    }
}

struct PerfToken {
    let stage: PerfStage
    let start: Double
    let state: OSSignpostIntervalState
}

final class PerfStats: Sendable {
    static let shared = PerfStats()

    private struct Samples {
        var average = [Double](repeating: 0, count: PerfStage.allCases.count)
        var count = [Int](repeating: 0, count: PerfStage.allCases.count)
        var last = [Double](repeating: 0, count: PerfStage.allCases.count)
    }

    private let signposter = OSSignposter(subsystem: "com.aryanwf.kestrel", category: "perf")
    private let samples = OSAllocatedUnfairLock(initialState: Samples())

    private static let alpha = 0.12

    private static let stale = 4.0

    func begin(_ stage: PerfStage) -> PerfToken {
        let id = signposter.makeSignpostID()
        let state: OSSignpostIntervalState
        switch stage {
        case .detector: state = signposter.beginInterval("detector", id: id)
        case .plates: state = signposter.beginInterval("plates", id: id)
        case .lock: state = signposter.beginInterval("lock", id: id)
        case .motion: state = signposter.beginInterval("motion", id: id)
        case .tracker: state = signposter.beginInterval("tracker", id: id)
        case .classifier: state = signposter.beginInterval("classifier", id: id)
        case .reranker: state = signposter.beginInterval("reranker", id: id)
        case .prints: state = signposter.beginInterval("prints", id: id)
        case .hud: state = signposter.beginInterval("hud", id: id)
        }
        return PerfToken(stage: stage, start: CACurrentMediaTime(), state: state)
    }

    @discardableResult
    func end(_ token: PerfToken) -> Double {
        let ms = (CACurrentMediaTime() - token.start) * 1000
        switch token.stage {
        case .detector: signposter.endInterval("detector", token.state)
        case .plates: signposter.endInterval("plates", token.state)
        case .lock: signposter.endInterval("lock", token.state)
        case .motion: signposter.endInterval("motion", token.state)
        case .tracker: signposter.endInterval("tracker", token.state)
        case .classifier: signposter.endInterval("classifier", token.state)
        case .reranker: signposter.endInterval("reranker", token.state)
        case .prints: signposter.endInterval("prints", token.state)
        case .hud: signposter.endInterval("hud", token.state)
        }
        record(token.stage, ms: ms)
        return ms
    }

    @discardableResult
    func measure<T>(_ stage: PerfStage, _ body: () -> T) -> T {
        let token = begin(stage)
        defer { end(token) }
        return body()
    }

    func record(_ stage: PerfStage, ms: Double) {
        let i = stage.rawValue
        let now = CACurrentMediaTime()
        samples.withLock {
            $0.average[i] = $0.count[i] == 0 ? ms : $0.average[i] * (1 - Self.alpha) + ms * Self.alpha
            $0.count[i] += 1
            $0.last[i] = now
        }
    }

    func recent(_ stage: PerfStage) -> Double? {
        let i = stage.rawValue
        let now = CACurrentMediaTime()
        return samples.withLock {
            guard $0.count[i] > 0, now - $0.last[i] < Self.stale else { return nil }
            return $0.average[i]
        }
    }

    func estimate(_ stage: PerfStage, fallback: Double) -> Double {
        let i = stage.rawValue
        return samples.withLock { $0.count[i] > 0 ? $0.average[i] : fallback }
    }

    func line(profile: String, mode: String, fps: Double, thermal: ProcessInfo.ThermalState) -> String {
        var parts = ["PRF \(profile) \(mode) CAM \(Int(fps.rounded()))FPS"]
        for stage in PerfStage.allCases {
            if let ms = recent(stage) {
                parts.append("\(stage.tag) \(String(format: "%.1f", ms))")
            } else if stage == .detector || stage == .hud {
                parts.append("\(stage.tag) --")
            }
        }
        parts.append("THERM \(Self.thermalTag(thermal))")
        return parts.joined(separator: " ")
    }

    static func thermalTag(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "NOM"
        case .fair: return "FAIR"
        case .serious: return "SER"
        case .critical: return "CRIT"
        @unknown default: return "?"
        }
    }
}
