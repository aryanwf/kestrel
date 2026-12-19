import Foundation
import QuartzCore

final class ANEScheduler: @unchecked Sendable {
    static let shared = ANEScheduler()

    enum Stage: Int, CaseIterable {
        case plates = 0
        case classifier
        case reranker
        case prints

        var perf: PerfStage {
            switch self {
            case .plates: return .plates
            case .classifier: return .classifier
            case .reranker: return .reranker
            case .prints: return .prints
            }
        }

        var fallbackMs: Double {
            switch self {
            case .plates: return 2.5
            case .classifier: return 10
            case .reranker: return 6
            case .prints: return 3
            }
        }

        var cap: Int {
            switch self {
            case .plates: return 10
            case .classifier: return 6
            case .reranker: return 6
            case .prints: return 4
            }
        }
    }

    private struct Job {
        let id: Int
        let stage: Stage
        let queued: Double
        let expires: Double
        let work: () -> Void
        let dropped: (() -> Void)?
    }

    private static let margin = 0.0015
    private static let plateShare = 0.6
    private static let starvation = 1.5

    private let queue = DispatchQueue(label: "kestrel.ane", qos: .userInitiated)
    private let lock = NSLock()

    private var jobs: [Job] = []
    private var nextID = 0
    private var pumpQueued = false
    private var period = 1.0 / 45
    private var detectorBusy = false
    private var detectorStart = 0.0
    private var lockActive = false
    private var thermal = ProcessInfo.ThermalState.nominal
    private var runs = [Int](repeating: 0, count: Stage.allCases.count)
    private var spent = [Double](repeating: 0, count: Stage.allCases.count)
    private var limits = [Int](repeating: 99, count: Stage.allCases.count)
    private var lastForced = 0.0

    func setPeriod(_ seconds: Double) {
        lock.lock()
        period = min(max(seconds, 0.008), 0.2)
        lock.unlock()
    }

    func setLockActive(_ active: Bool) {
        lock.lock()
        lockActive = active
        lock.unlock()
    }

    func setThermal(_ state: ProcessInfo.ThermalState) {
        lock.lock()
        thermal = state
        lock.unlock()
        kick()
    }

    func setClassifierLimit(_ count: Int) {
        lock.lock()
        limits[Stage.classifier.rawValue] = max(1, count)
        limits[Stage.reranker.rawValue] = max(1, count)
        lock.unlock()
    }

    func detectorBegan() {
        lock.lock()
        detectorBusy = true
        detectorStart = CACurrentMediaTime()
        for i in runs.indices {
            runs[i] = 0
            spent[i] = 0
        }
        lock.unlock()
    }

    func detectorEnded() {
        lock.lock()
        detectorBusy = false
        lock.unlock()
        kick()
    }

    @discardableResult
    func submit(_ stage: Stage, maxAge: Double, work: @escaping () -> Void, dropped: (() -> Void)? = nil) -> Bool {
        lock.lock()
        if isPaused(stage) || jobs.reduce(0, { $0 + ($1.stage == stage ? 1 : 0) }) >= stage.cap {
            lock.unlock()
            return false
        }
        nextID += 1
        let now = CACurrentMediaTime()
        jobs.append(Job(id: nextID, stage: stage, queued: now, expires: now + maxAge, work: work, dropped: dropped))
        lock.unlock()
        kick()
        return true
    }

    func accepts(_ stage: Stage) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isPaused(stage)
    }

    private func isPaused(_ stage: Stage) -> Bool {
        switch thermal {
        case .nominal, .fair: return false
        case .serious: return stage == .classifier || stage == .reranker
        default: return true
        }
    }

    private func kick() {
        lock.lock()
        if pumpQueued {
            lock.unlock()
            return
        }
        pumpQueued = true
        lock.unlock()
        queue.async { [self] in pump() }
    }

    private func pump() {
        var waitingAtEnd = false
        while true {
            var dropped: [() -> Void] = []
            var picked: Job?

            lock.lock()
            pumpQueued = false
            let now = CACurrentMediaTime()
            jobs.removeAll { job in
                guard now > job.expires || isPaused(job.stage) else { return false }
                if let d = job.dropped { dropped.append(d) }
                return true
            }
            if !detectorBusy, !jobs.isEmpty {
                picked = pick(now: now)
            }
            waitingAtEnd = !jobs.isEmpty
            lock.unlock()

            dropped.forEach { $0() }
            guard let job = picked else { break }

            let token = PerfStats.shared.begin(job.stage.perf)
            job.work()
            let ms = PerfStats.shared.end(token)

            lock.lock()
            spent[job.stage.rawValue] += ms / 1000
            runs[job.stage.rawValue] += 1
            lock.unlock()
        }

        if waitingAtEnd {
            queue.asyncAfter(deadline: .now() + 0.1) { [self] in kick() }
        }
    }

    private func pick(now: Double) -> Job? {
        let idle = now - detectorStart > 0.25
        let detectorMs = PerfStats.shared.estimate(.detector, fallback: 8) / 1000
        let reserve = lockActive ? PerfStats.shared.estimate(.lock, fallback: 2.5) / 1000 : 0
        let nextStart = idle ? Double.infinity : detectorStart + period
        let gap = nextStart - now - reserve - Self.margin
        let window = max(0.001, period - detectorMs - reserve)

        let ordered = jobs.indices.sorted { a, b in
            let x = jobs[a]
            let y = jobs[b]
            return x.stage.rawValue != y.stage.rawValue ? x.stage.rawValue < y.stage.rawValue : x.id < y.id
        }
        let lowerWaiting = jobs.contains { $0.stage != .plates }

        for index in ordered {
            let job = jobs[index]
            let s = job.stage.rawValue
            if !idle, runs[s] >= limits[s] { continue }
            let cost = PerfStats.shared.estimate(job.stage.perf, fallback: job.stage.fallbackMs) / 1000
            var fits = cost <= gap
            if fits, job.stage == .plates, lowerWaiting, spent[s] + cost > Self.plateShare * window { fits = false }
            if !fits, job.stage != .plates, now - job.queued > Self.starvation, now - lastForced > 1, cost <= period {
                fits = true
                lastForced = now
            }
            if fits {
                jobs.remove(at: index)
                return job
            }
        }
        return nil
    }
}
