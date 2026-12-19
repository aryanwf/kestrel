import SwiftUI
import QuartzCore

@Observable
final class HUDClock {
    private(set) var time = 0.0

    private final class Target: NSObject {
        weak var clock: HUDClock?

        @objc func tick(_ link: CADisplayLink) {
            clock?.time = link.targetTimestamp
        }
    }

    private let target = Target()
    @ObservationIgnored private var link: CADisplayLink?

    func start() {
        guard link == nil else { return }
        target.clock = self
        let link = CADisplayLink(target: target, selector: #selector(Target.tick(_:)))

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
