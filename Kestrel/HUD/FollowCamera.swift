import SwiftUI
import QuartzCore

final class FollowCamera {

    static let maxZoom: CGFloat = 2.4
    private static let targetFill: CGFloat = 0.42
    private static let springRate = 4.5
    private static let zoomDeadband = 0.12

    var lockSource: (() -> TargetLockState?)?
    var frameSize: () -> CGSize = { .zero }

    private(set) var zoom: CGFloat = 1
    private(set) var centre = CGPoint.zero

    private var viewSize = CGSize.zero
    private var spring = SIMD3<Double>(repeating: 0)
    private var springVelocity = SIMD3<Double>(repeating: 0)
    private var goalCentre = CGPoint.zero
    private var goalZoom: CGFloat = 1
    private var lastTime = 0.0
    private var enabled = false
    private var enabledRead = -10.0

    var isIdentity: Bool { zoom <= 1.0005 }

    private var middle: CGPoint { CGPoint(x: viewSize.width / 2, y: viewSize.height / 2) }

    func advance(now: Double, viewSize: CGSize) -> Bool {
        guard viewSize.width > 0, viewSize.height > 0 else { return false }
        if self.viewSize != viewSize {
            self.viewSize = viewSize
            resetToIdentity()
        }
        if now - enabledRead > 0.25 {
            enabledRead = now
            enabled = HUDOptions.followEnabled
        }
        let dt = lastTime > 0 ? min(max(now - lastTime, 0), 0.05) : 1.0 / 60
        lastTime = now

        updateGoal(now: now)

        let previousZoom = zoom
        let previousCentre = centre
        let target = SIMD3<Double>(Double(goalCentre.x), Double(goalCentre.y), log(Double(goalZoom)))
        let rate = Self.springRate
        let acceleration = rate * rate * (target - spring) - 2 * rate * springVelocity
        springVelocity += acceleration * dt
        spring += springVelocity * dt

        let remaining = target - spring
        if abs(remaining.x) < 0.05, abs(remaining.y) < 0.05, abs(remaining.z) < 0.0005,
           abs(springVelocity.x) < 0.5, abs(springVelocity.y) < 0.5, abs(springVelocity.z) < 0.002 {
            spring = target
            springVelocity = .zero
        }

        zoom = CGFloat(exp(spring.z))
        let halfWidth = viewSize.width / (2 * zoom)
        let halfHeight = viewSize.height / (2 * zoom)
        centre = CGPoint(
            x: min(max(CGFloat(spring.x), halfWidth), viewSize.width - halfWidth),
            y: min(max(CGFloat(spring.y), halfHeight), viewSize.height - halfHeight)
        )
        return zoom != previousZoom || centre != previousCentre
    }

    func apply(_ rect: CGRect) -> CGRect {
        guard !isIdentity else { return rect }
        let mid = middle
        return CGRect(x: (rect.minX - centre.x) * zoom + mid.x, y: (rect.minY - centre.y) * zoom + mid.y,
                      width: rect.width * zoom, height: rect.height * zoom)
    }

    func apply(_ point: CGPoint) -> CGPoint {
        guard !isIdentity else { return point }
        let mid = middle
        return CGPoint(x: (point.x - centre.x) * zoom + mid.x, y: (point.y - centre.y) * zoom + mid.y)
    }

    func original(_ point: CGPoint) -> CGPoint {
        guard !isIdentity else { return point }
        let mid = middle
        return CGPoint(x: (point.x - mid.x) / zoom + centre.x, y: (point.y - mid.y) / zoom + centre.y)
    }

    var transform: CGAffineTransform {
        let mid = middle
        return CGAffineTransform(a: zoom, b: 0, c: 0, d: zoom, tx: zoom * (mid.x - centre.x), ty: zoom * (mid.y - centre.y))
    }

    private func resetToIdentity() {
        let mid = middle
        zoom = 1
        centre = mid
        goalCentre = mid
        goalZoom = 1
        spring = SIMD3<Double>(Double(mid.x), Double(mid.y), 0)
        springVelocity = .zero
    }

    private func updateGoal(now: Double) {
        let lock = enabled ? lockSource?() : nil
        guard let lock, lock.phase != .lost else {
            goalCentre = middle
            goalZoom = 1
            return
        }
        guard lock.phase == .locked else { return }

        let rect = HUDGeometry.viewRect(lock.predictedRect(at: now), viewSize: viewSize, frameSize: frameSize())
        guard rect.width > 0, rect.height > 0, rect.midX.isFinite, rect.midY.isFinite else { return }
        let fill = max(rect.width / viewSize.width, rect.height / viewSize.height)
        let wanted = min(max(Self.targetFill / max(fill, 0.01), 1), Self.maxZoom)
        if abs(log(Double(wanted / goalZoom))) > Self.zoomDeadband { goalZoom = wanted }
        goalCentre = CGPoint(x: rect.midX, y: rect.midY)
    }
}
