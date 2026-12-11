import Foundation

struct AdaptiveRate {
    static let slowHold = 3.0
    static let fastHold = 10.0
    private static let window = 1.0
    private static let minSamples = 5

    let slowMs: Double
    let fastMs: Double

    private var samples: [(t: Double, ms: Double)] = []
    private var since: Double?

    private(set) var halved = false

    private(set) var averageMs = 0.0

    init(fps: Int = 60) {
        let frameMs = 1000.0 / Double(max(fps, 1))
        slowMs = frameMs * 0.9
        fastMs = frameMs * 0.62
    }

    mutating func record(ms: Double, at t: Double, eligible: Bool = true) {
        samples.append((t, ms))
        samples.removeAll { t - $0.t > Self.window }
        guard samples.count >= Self.minSamples else { return }
        averageMs = samples.reduce(0) { $0 + $1.ms } / Double(samples.count)

        if !halved {
            guard eligible, averageMs > slowMs else {
                since = nil
                return
            }
            let start = since ?? t
            since = start
            if t - start >= Self.slowHold { switchMode(halved: true) }
        } else {
            guard averageMs < fastMs else {
                since = nil
                return
            }
            let start = since ?? t
            since = start
            if t - start >= Self.fastHold { switchMode(halved: false) }
        }
    }

    private mutating func switchMode(halved value: Bool) {
        halved = value
        since = nil
        samples.removeAll()
    }
}
