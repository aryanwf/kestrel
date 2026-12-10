import SwiftUI
import QuartzCore

/// Render clock for the box overlay: one `CADisplayLink` tick per display refresh (up to 120 Hz on ProMotion), with
/// the frame's own presentation time. The overlay advances by that time, so every frame moves by an even step no
/// matter how late the main thread ran, and a 45 or 60 Hz camera does not alias against a throttled timeline.
final class HUDClock: ObservableObject {
    /// Presentation time of the frame being drawn, on the `CACurrentMediaTime` clock. 0 before the first tick.
    @Published private(set) var time = 0.0

    private final class Target: NSObject {
        weak var clock: HUDClock?

        @objc func tick(_ link: CADisplayLink) {
            clock?.time = link.targetTimestamp
        }
    }

    private let target = Target()
    private var link: CADisplayLink?

    func start() {
        guard link == nil else { return }
        target.clock = self
        let link = CADisplayLink(target: target, selector: #selector(Target.tick(_:)))
        // Uniform 120 Hz where the screen has it (60 elsewhere); never 30-ish and never uneven steps in between.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    deinit {
        link?.invalidate()
    }
}
