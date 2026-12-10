import Foundation

/// Decides when the detector should drop from every camera frame (60 Hz) to every second frame (30 Hz).
/// Rolling average inference time above `slowMs` for `slowHold` seconds halves the rate; it recovers when
/// the average stays under `fastMs` for `fastHold` seconds. Pure logic, the caller supplies the clock.
struct AdaptiveRate {
    static let slowMs = 14.0
    static let fastMs = 9.0
    static let slowHold = 3.0
    static let fastHold = 10.0
    private static let window = 1.0
    private static let minSamples = 5

    private var samples: [(t: Double, ms: Double)] = []
    private var since: Double?
    /// True while detection runs at half rate.
    private(set) var halved = false
    /// Rolling average of the last second, in milliseconds.
    private(set) var averageMs = 0.0

    /// Records one inference. `eligible` is false when the camera is not delivering about 60 fps, since
    /// skipping frames would not help then.
    mutating func record(ms: Double, at t: Double, eligible: Bool = true) {
        samples.append((t, ms))
        samples.removeAll { t - $0.t > Self.window }
        guard samples.count >= Self.minSamples else { return }
        averageMs = samples.reduce(0) { $0 + $1.ms } / Double(samples.count)

        if !halved {
            guard eligible, averageMs > Self.slowMs else {
                since = nil
                return
            }
            let start = since ?? t
            since = start
            if t - start >= Self.slowHold { switchMode(halved: true) }
        } else {
            guard averageMs < Self.fastMs else {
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
