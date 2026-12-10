import SwiftUI
import QuartzCore

/// Tracker debug overlay (Settings > tracker debug): tentative tracks in cyan, lost tracks in orange (dashed, at
/// the position the tracker predicts for them), and for every confirmed track the last matched detection in magenta
/// next to the smoothed box that the HUD draws.
struct TrackerDebugLayer: View {
    let tracks: [Track]
    let debugTracks: [Track]
    let frameSize: CGSize

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            let now = CACurrentMediaTime()
            Canvas { context, size in
                draw(&context, size: size, now: now)
            }
        }
        .allowsHitTesting(false)
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize, now: Double) {
        guard frameSize.width > 0, frameSize.height > 0 else { return }

        for t in tracks {
            guard let m = t.measured else { continue }
            let elapsed = min(max(now - t.rectTime, 0), 0.25)
            let warped = t.motionTime > 0 ? EgoMotion.shared.warp(m, from: t.motionTime, elapsed: elapsed) : m
            let r = HUDGeometry.viewRect(warped, viewSize: size, frameSize: frameSize)
            context.stroke(Path(r), with: .color(Color.pink.opacity(0.85)), lineWidth: 1)
        }

        for t in debugTracks {
            let r = HUDGeometry.viewRect(t.predictedRect(at: now), viewSize: size, frameSize: frameSize)
            // Confirmed tracks the display policy hides (strict mode) are grey and dim, with their confidence.
            let hidden = t.lifecycle == .confirmed
            let colour: Color = hidden ? .white : (t.lifecycle == .lost ? .orange : .cyan)
            context.stroke(Path(r), with: .color(colour.opacity(hidden ? 0.45 : 0.9)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            let tag = hidden ? String(format: "H%d %.2f", t.id, t.confidence) : (t.lifecycle == .lost ? "L\(t.id)" : "T\(t.id)")
            let text = context.resolve(Text(tag).font(.system(size: 8, weight: .medium, design: .monospaced)).foregroundColor(colour))
            context.draw(text, at: CGPoint(x: r.minX + 2, y: r.minY + 2), anchor: .topLeading)
        }
    }
}
