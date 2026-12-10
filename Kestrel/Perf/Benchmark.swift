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

/// One detector fed with live camera frames for a few seconds. The normal detector idles meanwhile (the target lock
/// keeps running). The first results are skipped so the model's first-use setup is not counted.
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

    /// Camera frame queue.
    func feed(_ buffer: CVPixelBuffer, captureTime: Double) {
        detector.process(buffer, time: CACurrentMediaTime(), captureTime: captureTime)
    }

    /// Gives up (no frames arrived).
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
}

struct BenchReport: Codable, Equatable {
    var date: Date
    var device: String
    var cameraFPS: Double
    var profile: String
    var thermalStart: String
    var thermalEnd: String
    var entries: [BenchEntry]
    /// "FAST" or "BALANCED".
    var recommended: String
    /// For BALANCED: use YOLO26m.
    var recommendedM: Bool
    var note: String

    var text: String {
        var lines = ["KESTREL BENCHMARK // \(device) // CAM \(Int(cameraFPS.rounded()))FPS // PROFILE \(profile) // THERM \(thermalStart)>\(thermalEnd)"]
        for e in entries {
            lines.append(String(format: "YOLO26%@ MEAN %.1fMS P95 %.1fMS %.0fHZ (%d RUNS)", e.model.uppercased(), e.meanMs, e.p95Ms, e.hz, e.samples))
        }
        lines.append("RECOMMENDED // \(recommended)" + (recommended == "BALANCED" ? (recommendedM ? " WITH YOLO26M" : " WITH YOLO26S") : ""))
        if !note.isEmpty { lines.append(note) }
        return lines.joined(separator: "\n")
    }
}

/// Settings > BENCHMARK: runs YOLO26n, s and m for about 3 s each on live frames, stores the numbers and
/// recommends a profile. Needs the camera running.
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
        status = "STARTING"
        step(0, [], pipeline: pipeline, thermalStart: ProcessInfo.processInfo.thermalState)
    }

    private func step(_ index: Int, _ done: [BenchEntry], pipeline: VisionPipeline, thermalStart: ProcessInfo.ThermalState) {
        let choices = DetectorChoice.allCases
        guard index < choices.count else {
            finish(done, pipeline: pipeline, thermalStart: thermalStart)
            return
        }
        let choice = choices[index]
        status = "TESTING \(choice.title) (\(index + 1)/\(choices.count))"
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
            status = "FAILED // IS THE CAMERA RUNNING?"
            return
        }
        let pick = Self.recommend(entries)
        let report = BenchReport(
            date: Date(), device: Self.deviceID(), cameraFPS: pipeline.measuredCameraFPS,
            profile: Settings.perfProfile.title,
            thermalStart: PerfStats.thermalTag(thermalStart), thermalEnd: PerfStats.thermalTag(ProcessInfo.processInfo.thermalState),
            entries: entries, recommended: pick.profile.title, recommendedM: pick.useM, note: pick.note
        )
        self.report = report
        status = "DONE"
        if let data = try? JSONEncoder().encode(report), let json = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(json, forKey: SettingsKey.benchmarkReport)
        }
    }

    /// Applies the recommendation to the settings.
    func applyRecommendation() {
        guard let report else { return }
        if report.recommended == PerfProfile.fast.title {
            Settings.perfProfile = .fast
        } else {
            Settings.perfProfile = .balanced
            Settings.balancedUsesM = report.recommendedM
        }
    }

    /// The detector should use at most about half of a frame period (the rest is plates, lock, motion, tracking and
    /// vehicle ID): 11 ms at 45 fps, 16 ms at 30 fps. BALANCED is the everyday profile, MAX is only noted.
    static func recommend(_ entries: [BenchEntry]) -> (profile: PerfProfile, useM: Bool, note: String) {
        func mean(_ choice: DetectorChoice) -> Double? { entries.first { $0.model == choice.rawValue }?.meanMs }
        let balancedLimit = 11.0
        let maxLimit = 16.0
        var note = ""
        if let m = mean(.m), m <= maxLimit {
            note = String(format: "MAX FITS (YOLO26M %.1fMS <= %.0fMS). EXPECT HEAT.", m, maxLimit)
        }
        if let m = mean(.m), m <= balancedLimit { return (.balanced, true, note) }
        if let s = mean(.s), s <= balancedLimit { return (.balanced, false, note) }
        return (.fast, false, note)
    }

    private static func deviceID() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }
    }
}
