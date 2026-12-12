import Foundation

struct DetectorBudget {
    static let budgetMs = 1000.0 / 30.0
    static let holdSeconds = 5.0
    static let recoverSeconds = 3.0
    private static let window = 2.0
    private static let minSamples = 8

    private var samples: [(t: Double, ms: Double)] = []
    private var since: Double?

    private(set) var overBudget = false
    private(set) var achievableFPS = 30

    mutating func record(ms: Double, at t: Double) {
        samples.append((t, ms))
        samples.removeAll { t - $0.t > Self.window }
        guard samples.count >= Self.minSamples else { return }
        let average = samples.reduce(0) { $0 + $1.ms } / Double(samples.count)
        let exceeds = average > Self.budgetMs
        if exceeds {
            achievableFPS = max(1, Int((1000 / average).rounded()))
        }
        if exceeds == overBudget {
            since = nil
            return
        }
        let start = since ?? t
        since = start
        if t - start >= (exceeds ? Self.holdSeconds : Self.recoverSeconds) {
            overBudget = exceeds
            since = nil
        }
    }

    mutating func reset() {
        samples.removeAll()
        since = nil
        overBudget = false
    }

    var notice: String? {
        overBudget ? "Ultra is running at \(achievableFPS) fps" : nil
    }
}
