import Foundation
import os
import QuartzCore

/// Pipeline stages that are timed. `tag` is the footer abbreviation.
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

/// Per-stage timing: an os_signpost interval per call (Instruments > os_signpost, subsystem `com.aryanwf.kestrel`)
/// plus a rolling average in milliseconds for the footer and the scheduler. Thread-safe.
final class PerfStats {
    static let shared = PerfStats()

    private let signposter = OSSignposter(subsystem: "com.aryanwf.kestrel", category: "perf")
    private let lock = NSLock()
    private var average = [Double](repeating: 0, count: PerfStage.allCases.count)
    private var samples = [Int](repeating: 0, count: PerfStage.allCases.count)
    private var lastSample = [Double](repeating: 0, count: PerfStage.allCases.count)

    private static let alpha = 0.12
    /// A stage that has not run for this long shows `--`.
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

    /// Ends the interval, records it and returns its length in milliseconds.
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
        lock.lock()
        average[i] = samples[i] == 0 ? ms : average[i] * (1 - Self.alpha) + ms * Self.alpha
        samples[i] += 1
        lastSample[i] = CACurrentMediaTime()
        lock.unlock()
    }

    /// Rolling average in ms, or nil if the stage has not run recently.
    func recent(_ stage: PerfStage) -> Double? {
        let i = stage.rawValue
        lock.lock()
        defer { lock.unlock() }
        guard samples[i] > 0, CACurrentMediaTime() - lastSample[i] < Self.stale else { return nil }
        return average[i]
    }

    /// Rolling average in ms even when it is old, or `fallback` if the stage never ran.
    func estimate(_ stage: PerfStage, fallback: Double) -> Double {
        let i = stage.rawValue
        lock.lock()
        defer { lock.unlock() }
        return samples[i] > 0 ? average[i] : fallback
    }

    /// `PRF BALANCED DET S 45HZ CAM 45FPS DET 10.4 PLT 2.1 LCK 1.8 MOT 0.6 TRK 0.3 CLS 9.7 PRT 1.1 HUD 3.2 THERM NOM`. Stages that have not
    /// run for 4 s (no lock, no classifier model, no reranker yet) are left out.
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
