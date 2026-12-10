import SwiftUI
import QuartzCore

enum HUDStyle {
    static let amber = Color(red: 1.0, green: 0.75, blue: 0.0)
}

/// Draws tracks over an aspect-fill camera preview, redrawn every display frame with boxes
/// extrapolated from each track's velocity so they glide between detections.
struct OverlayLayer: View {
    let tracks: [Track]
    /// Pixel size of the upright frame the normalized rects refer to.
    let frameSize: CGSize
    /// Vehicle intel by `Track.displayID`, from `IntelService`.
    var intel: [String: VehicleIntel] = [:]
    var target: IntelTarget?
    var callouts: [SceneCallout] = []

    var body: some View {
        TimelineView(.animation) { _ in
            let now = CACurrentMediaTime()
            Canvas { context, size in
                draw(&context, size: size, now: now)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: Drawing

    private func draw(_ context: inout GraphicsContext, size: CGSize, now: Double) {
        guard frameSize.width > 0, frameSize.height > 0 else { return }

        // Aspect fill: scale so the frame covers the view, centre it, crop the overflow.
        let scale = max(size.width / frameSize.width, size.height / frameSize.height)
        let shown = CGSize(width: frameSize.width * scale, height: frameSize.height * scale)
        let origin = CGPoint(x: (size.width - shown.width) / 2, y: (size.height - shown.height) / 2)

        func toView(_ r: CGRect) -> CGRect {
            CGRect(
                x: origin.x + r.minX * shown.width,
                y: origin.y + r.minY * shown.height,
                width: r.width * shown.width,
                height: r.height * shown.height
            )
        }

        for track in tracks {
            let rect = toView(track.predictedRect(at: now))
            let isTarget = track.category == .veh && target?.trackID == track.displayID
            let colour = isTarget ? Color.red : boxColour(track)
            drawBrackets(in: &context, rect: rect, colour: colour)
            drawLabel(in: &context, rect: rect, text: label(track), colour: colour)

            if track.category == .veh {
                var line = 0
                if let sub = rangeText(track) {
                    drawBelow(in: &context, rect: rect, text: sub, colour: colour)
                    line += 1
                }
                if let info = intel[track.displayID] {
                    drawBelow(in: &context, rect: rect, text: info.display, colour: colour, line: line)
                    line += 1
                }
                if isTarget, let target {
                    drawBelow(in: &context, rect: rect, text: "TARGET // \(target.label)", colour: .red, line: line)
                }
                for plate in track.plateRects(at: now) {
                    drawPlate(in: &context, rect: toView(plate))
                }
            }
        }

        for callout in callouts {
            let remaining = callout.expires - now
            let alpha = max(0, min(1, remaining / 1.0, (now - callout.created) / 0.25 + 0.2))
            guard alpha > 0 else { continue }
            let rect = toView(callout.rect)
            var inner = context
            inner.opacity = alpha
            inner.stroke(Path(rect), with: .color(.white.opacity(0.8)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            drawLabel(in: &inner, rect: rect, text: callout.label, colour: .white, size: 10)
            for (i, fact) in callout.facts.enumerated() {
                drawBelow(in: &inner, rect: rect, text: fact, colour: .white, line: i)
            }
        }
    }

    private func label(_ t: Track) -> String {
        switch t.category {
        case .veh:
            var parts = [t.displayID, t.label]
            if let c = t.colour { parts.append(c.rawValue) }
            parts.append(String(format: "%.2f", t.confidence))
            return parts.joined(separator: " ")
        case .sig:
            return t.signal == .unknown ? t.displayID : "\(t.displayID) \(t.signal.rawValue)"
        case .ped, .cyc:
            return t.displayID
        case .sgn, .anm:
            return "\(t.displayID) \(t.label)"
        }
    }

    private func rangeText(_ t: Track) -> String? {
        guard let range = t.rangeM else { return nil }
        var text = "RNG~ " + String(format: "%.1f", range) + "M"
        if let mph = t.closingMph {
            let rounded = Int(abs(mph).rounded())
            if rounded >= 1 {
                text += (mph > 0 ? " CLOSING " : " OPENING ") + "\(rounded)MPH"
            }
        }
        return text
    }

    private func boxColour(_ t: Track) -> Color {
        switch t.category {
        case .veh: return HUDStyle.amber
        case .ped, .cyc: return .cyan
        case .sig:
            switch t.signal {
            case .red: return .red
            case .amber: return .orange
            case .green: return .green
            case .unknown: return .white
            }
        case .sgn, .anm: return .white
        }
    }

    private func drawBrackets(in context: inout GraphicsContext, rect: CGRect, colour: Color) {
        let len = max(6, min(rect.width, rect.height) * 0.25)
        var path = Path()
        // top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))
        // top-right
        path.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))
        // bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))
        // bottom-left
        path.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))
        context.stroke(path, with: .color(colour), lineWidth: 2)
    }

    private func drawLabel(in context: inout GraphicsContext, rect: CGRect, text: String, colour: Color, size: CGFloat = 11) {
        let resolved = context.resolve(
            Text(text)
                .font(.system(size: size, weight: .semibold, design: .monospaced))
                .foregroundColor(colour)
        )
        let textSize = resolved.measure(in: CGSize(width: 400, height: 40))
        let pad: CGFloat = 3
        let bg = CGRect(
            x: rect.minX,
            y: max(0, rect.minY - textSize.height - pad * 2),
            width: textSize.width + pad * 2,
            height: textSize.height + pad * 2
        )
        context.fill(Path(bg), with: .color(.black.opacity(0.75)))
        context.draw(resolved, at: CGPoint(x: bg.minX + pad, y: bg.minY + pad), anchor: .topLeading)
    }

    private func drawBelow(in context: inout GraphicsContext, rect: CGRect, text: String, colour: Color, line: Int = 0) {
        let resolved = context.resolve(
            Text(text)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(colour)
        )
        let textSize = resolved.measure(in: CGSize(width: 400, height: 40))
        let pad: CGFloat = 3
        let bg = CGRect(x: rect.minX, y: rect.maxY + 2 + CGFloat(line) * (textSize.height + pad * 2 + 1), width: textSize.width + pad * 2, height: textSize.height + pad * 2)
        context.fill(Path(bg), with: .color(.black.opacity(0.75)))
        context.draw(resolved, at: CGPoint(x: bg.minX + pad, y: bg.minY + pad), anchor: .topLeading)
    }

    private func drawPlate(in context: inout GraphicsContext, rect: CGRect) {
        context.fill(Path(rect), with: .color(.black))
        context.stroke(Path(rect), with: .color(HUDStyle.amber), lineWidth: 1.5)
        drawLabel(in: &context, rect: rect, text: "PLATE ▮▮▮▮▮▮▮ MASKED", colour: HUDStyle.amber, size: 9)
    }
}
