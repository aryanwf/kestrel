import Foundation

/// Decides when the detector should drop to a lower rate (30 Hz). Rolling average inference time above `slowMs`
/// for `slowHold` seconds lowers the rate; it recovers when the average stays under `fastMs` for `fastHold`
/// seconds. The limits scale with the camera frame rate: slow is 90% of a frame (20 ms at 45 fps), fast is 62%.
/// Pure logic, the caller supplies the clock.
struct AdaptiveRate {
    static let slowHold = 3.0
    static let fastHold = 10.0
    private static let window = 1.0
    private static let minSamples = 5

    let slowMs: Double
    let fastMs: Double

    private var samples: [(t: Double, ms: Double)] = []
    private var since: Double?
    /// True while detection runs at the lower rate.
    private(set) var halved = false
    /// Rolling average of the last second, in milliseconds.
    private(set) var averageMs = 0.0

    init(fps: Int = 60) {
        let frameMs = 1000.0 / Double(max(fps, 1))
        slowMs = frameMs * 0.9
        fastMs = frameMs * 0.62
    }

    /// Records one inference. `eligible` is false when the camera is not delivering close to its target rate, or the
    /// profile never lowers the rate, since skipping frames would not help then.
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
