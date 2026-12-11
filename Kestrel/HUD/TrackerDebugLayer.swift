import SwiftUI
import QuartzCore

/// Debug text block at the bottom of the screen (Settings > Advanced): pipeline mode, fps, tracker and camera-motion
/// numbers, the per-stage timing line and the plate model status. Not shown in normal use.
struct DebugInfoView: View {
    let model: AppModel
    let tracker: Bool
    let perf: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: HUDStyle.panelRefresh)) { _ in
            VStack(alignment: .leading, spacing: 1) {
                Text("\(model.pipelineMode)  \(String(format: "%.1f", model.inferenceMs)) ms  \(Int(model.fps.rounded())) fps")
                if tracker {
                    let t = model.trackerInfo
                    Text(String(format: "tracks %d (+%d tentative, %d lost)  motion %+.1f,%+.1f scale %+.1f%%  %@%@ gain %.2f  vis %.1f ms",
                                t.confirmed, t.tentative, t.lost, t.cmcDX, t.cmcDY, t.cmcScale * 100,
                                t.gyroOK ? "gyro " : "no gyro ", t.visualOK ? "img" : "no img", t.gyroGain, t.visualMs))
                }
                if tracker {
                    ForEach(Array(CarIDDebug.shared.lines().enumerated()), id: \.offset) { _, line in
                        Text(line)
                    }
                }
                if tracker || perf {
                    Text(PerfStats.shared.line(profile: Settings.perfProfile.title, mode: model.pipelineMode,
                                               fps: model.fps, thermal: ProcessInfo.processInfo.thermalState))
                }
                if let status = model.plateStatus {
                    Text("Plate model: \(status)")
                }
            }
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundColor(HUDStyle.amber)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .shadow(color: .black.opacity(0.6), radius: 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .allowsHitTesting(false)
    }
}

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
