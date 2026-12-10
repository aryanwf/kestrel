import SwiftUI

/// Maps normalized frame rects to view coordinates. Same aspect-fill mapping as `OverlayLayer`.
enum HUDGeometry {
    static func viewRect(_ rect: CGRect, viewSize: CGSize, frameSize: CGSize) -> CGRect {
        guard frameSize.width > 0, frameSize.height > 0 else { return .zero }
        let scale = max(viewSize.width / frameSize.width, viewSize.height / frameSize.height)
        let shown = CGSize(width: frameSize.width * scale, height: frameSize.height * scale)
        let origin = CGPoint(x: (viewSize.width - shown.width) / 2, y: (viewSize.height - shown.height) / 2)
        return CGRect(
            x: origin.x + rect.minX * shown.width,
            y: origin.y + rect.minY * shown.height,
            width: rect.width * shown.width,
            height: rect.height * shown.height
        )
    }

    /// Inverse of `viewRect` for a point: view coordinates to normalized frame coordinates (clamped to the frame).
    static func framePoint(_ point: CGPoint, viewSize: CGSize, frameSize: CGSize) -> CGPoint {
        guard frameSize.width > 0, frameSize.height > 0 else { return .zero }
        let scale = max(viewSize.width / frameSize.width, viewSize.height / frameSize.height)
        let shown = CGSize(width: frameSize.width * scale, height: frameSize.height * scale)
        let origin = CGPoint(x: (viewSize.width - shown.width) / 2, y: (viewSize.height - shown.height) / 2)
        return CGPoint(
            x: min(max((point.x - origin.x) / shown.width, 0), 1),
            y: min(max((point.y - origin.y) / shown.height, 0), 1)
        )
    }

    /// Inverse of `viewRect` for a rect.
    static func frameRect(_ rect: CGRect, viewSize: CGSize, frameSize: CGSize) -> CGRect {
        let a = framePoint(CGPoint(x: rect.minX, y: rect.minY), viewSize: viewSize, frameSize: frameSize)
        let b = framePoint(CGPoint(x: rect.maxX, y: rect.maxY), viewSize: viewSize, frameSize: frameSize)
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    /// Smallest box containing the point wins (so a car in front of a bigger truck is picked).
    /// `slop` grows each box a little so small boxes are easy to hit.
    static func hitTest(point: CGPoint, items: [(id: String, rect: CGRect)], viewSize: CGSize, frameSize: CGSize, slop: CGFloat = 12) -> String? {
        var best: (id: String, area: CGFloat)?
        for item in items {
            let rect = viewRect(item.rect, viewSize: viewSize, frameSize: frameSize).insetBy(dx: -slop, dy: -slop)
            guard rect.contains(point) else { continue }
            let area = rect.width * rect.height
            if best == nil || area < best!.area { best = (item.id, area) }
        }
        return best?.id
    }
}
