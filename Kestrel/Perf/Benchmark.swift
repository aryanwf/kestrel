import Foundation
import Combine
import CoreVideo
import QuartzCore

struct BenchStats {
    var meanMs: Double
    var p95Ms: Double
    var hz: Double
    var samples: Int
}

final class BenchRun {
    let detector: Detector
    private let seconds: Double
    private let completion: (BenchStats?) -> Void
    private let lock = NSLock()
    private var samples: [Double] = []
    private var seen = 0
    private var startedAt = 0.0
    private var finished = false

    private static let warmup = 10

    init(detector: Detector, seconds: Double, completion: @escaping (BenchStats?) -> Void) {
        self.detector = detector
        self.seconds = seconds
        self.completion = completion
        detector.reportsToScheduler = false
        detector.onResult = { [weak self] result in self?.receive(result) }
    }

    func feed(_ buffer: CVPixelBuffer, captureTime: Double) {
        detector.process(buffer, time: CACurrentMediaTime(), captureTime: captureTime)
    }

    func abort() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        completion(nil)
    }

    private func receive(_ result: DetectionResult) {
        let now = CACurrentMediaTime()
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        seen += 1
        if seen <= Self.warmup {
            if seen == Self.warmup { startedAt = now }
            lock.unlock()
            return
        }
        samples.append(result.inferenceMs)
        let elapsed = now - startedAt
        guard elapsed >= seconds else {
            lock.unlock()
            return
        }
        finished = true
        let values = samples.sorted()
        lock.unlock()

        let mean = values.reduce(0, +) / Double(values.count)
        let p95 = values[min(values.count - 1, Int(Double(values.count) * 0.95))]
        completion(BenchStats(meanMs: mean, p95Ms: p95, hz: Double(values.count) / max(elapsed, 0.001), samples: values.count))
    }
}

struct BenchEntry: Codable, Equatable {
    var model: String
    var meanMs: Double
    var p95Ms: Double
    var hz: Double
    var samples: Int

    private static let tiers = [60, 45, 30]

    var achievableFPS: Double { meanMs > 0 ? 1000 / meanMs : 0 }

    var fitText: String {
        guard let tier = Self.tiers.first(where: { achievableFPS >= Double($0) }) else { return "below 30 fps" }
        return "fits \(tier) fps"
    }
}

struct BenchReport: Codable, Equatable {
    var date: Date
    var device: String
    var cameraFPS: Double
    var profile: String
    var thermalStart: String
    var thermalEnd: String
    var entries: [BenchEntry]

    var recommended: String
    var note: String

    var text: String {
        var lines = ["Kestrel benchmark: \(device), camera \(Int(cameraFPS.rounded())) fps, profile \(profile), thermal \(thermalStart) to \(thermalEnd)"]
        for e in entries {
            lines.append(String(format: "%@ %.1f ms · %.0f fps · %@ · p95 %.1f ms", e.model.uppercased(), e.meanMs, e.achievableFPS, e.fitText, e.p95Ms))
        }
        lines.append("Recommended profile: \(recommended)")
        if !note.isEmpty { lines.append(note) }
        return lines.joined(separator: "\n")
    }
}

final class DetectorBenchmark: ObservableObject {
    static let shared = DetectorBenchmark()

    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var report: BenchReport?

    weak var pipeline: VisionPipeline?

    private static let seconds = 3.0

    init() {
        if let json = UserDefaults.standard.string(forKey: SettingsKey.benchmarkReport),
           let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(BenchReport.self, from: data) {
            report = decoded
        }
    }

    func start() {
        guard !running, let pipeline else { return }
        running = true
        status = "Starting"
        step(0, [], pipeline: pipeline, thermalStart: ProcessInfo.processInfo.thermalState)
    }

    private func step(_ index: Int, _ done: [BenchEntry], pipeline: VisionPipeline, thermalStart: ProcessInfo.ThermalState) {
        let choices = DetectorChoice.allCases
        guard index < choices.count else {
            finish(done, pipeline: pipeline, thermalStart: thermalStart)
            return
        }
        let choice = choices[index]
        status = "Testing \(choice.title) (\(index + 1)/\(choices.count))"
        pipeline.runBenchmark(choice, seconds: Self.seconds) { [weak self] stats in
            DispatchQueue.main.async {
                guard let self else { return }
                var next = done
                if let stats {
                    next.append(BenchEntry(model: choice.rawValue, meanMs: stats.meanMs, p95Ms: stats.p95Ms, hz: stats.hz, samples: stats.samples))
                }
                self.step(index + 1, next, pipeline: pipeline, thermalStart: thermalStart)
            }
        }
    }

    private func finish(_ entries: [BenchEntry], pipeline: VisionPipeline, thermalStart: ProcessInfo.ThermalState) {
        running = false
        guard !entries.isEmpty else {
            status = "Benchmark failed. Is the camera running?"
            return
        }
        let pick = Self.recommend(entries)
        let report = BenchReport(
            date: Date(), device: Self.deviceID(), cameraFPS: pipeline.measuredCameraFPS,
            profile: Settings.perfProfile.title,
            thermalStart: PerfStats.thermalTag(thermalStart), thermalEnd: PerfStats.thermalTag(ProcessInfo.processInfo.thermalState),
            entries: entries, recommended: pick.profile.title, note: pick.note
        )
        self.report = report
        status = "Done"
        if let data = try? JSONEncoder().encode(report), let json = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(json, forKey: SettingsKey.benchmarkReport)
        }
    }

    func applyRecommendation() {
        guard let report else { return }
        Settings.perfProfile = PerfProfile.allCases.first { $0.title == report.recommended } ?? .balanced
    }

    private static let ultraBudgetMs = DetectorBudget.budgetMs

    static func recommend(_ entries: [BenchEntry]) -> (profile: PerfProfile, note: String) {
        let m = entries.first { $0.model == DetectorChoice.l.rawValue }?.meanMs
        guard let m else { return (.balanced, "YOLO26L DID NOT RUN") }
        var notes: [String] = []
        if m > 20 {
            notes.append(String(format: "YOLO26l %.1f ms is over 20 ms: Balanced would drop to 30 Hz.", m))
            return (.fast, notes.joined(separator: " "))
        }
        notes.append(String(format: "YOLO26l %.1f ms fits Balanced (limit 20 ms).", m))
        if m <= 16 { notes.append("Max fits too. Expect heat.") }
        if let x = entries.first(where: { $0.model == DetectorChoice.x.rawValue })?.meanMs {
            if x <= ultraBudgetMs {
                notes.append(String(format: "YOLO26x %.1f ms fits 30 fps: Ultra is recommended.", x))
                return (.ultra, notes.joined(separator: " "))
            }
            notes.append(String(format: "YOLO26x %.1f ms is over %.0f ms: Ultra would run below 30 fps.", x, ultraBudgetMs))
        }
        return (.balanced, notes.joined(separator: " "))
    }
    private static func deviceID() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }
    }
}
