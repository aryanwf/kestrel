import SwiftUI
import QuartzCore

/// Per-track strings and measured text sizes, so the Canvas does not rebuild them every display frame.
/// Only touched from the Canvas draw closure (main thread).
final class OverlayCache {
    struct Texts {
        var rectTime: Double
        var metric: Bool
        var isTarget: Bool
        var tenths: Int
        var intel: VehicleIntel?
        var targetLabel: String?
        var status: VehicleStatus?

        var tab = ""
        var range: String?
        var intelLine: String?
        var targetTag = ""
        var targetSub = ""
        var targetTrack = ""
        var readout = ""
    }

    struct SizeKey: Hashable {
        let text: String
        let size: CGFloat
        let bold: Bool
    }

    var texts: [Int: Texts] = [:]
    var sizes: [SizeKey: CGSize] = [:]
    var lastPrune = 0.0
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
    var metric = Settings.isMetric
    var showPlates = Settings.showPlates
    var maskPlates = Settings.maskPlates

    @State private var cache = OverlayCache()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { _ in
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

        pruneCache(now: now)
        let visible = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60)

        for track in tracks {
            let rect = toView(track.predictedRect(at: now))
            guard rect.intersects(visible) else { continue }
            // Boxes that lost their detection fade out instead of vanishing.
            let fade = track.opacity(at: now)
            guard fade > 0.02 else { continue }
            var tc = context
            tc.opacity = fade
            switch track.category {
            case .veh:
                drawVehicle(&tc, track: track, rect: rect, now: now, size: size, plateRects: track.plateRects(at: now).map(toView))
            case .sig:
                let colour = HUDStyle.signalColour(track.signal)
                drawThinBox(&tc, rect: rect, colour: colour)
                let text = track.signal == .unknown ? track.displayID : "\(track.displayID) \(track.signal.rawValue)"
                drawTab(&tc, text, x: rect.minX, bottom: rect.minY - 1, size: 8, weight: .medium, fg: colour,
                        bg: Color.black.opacity(0.55), bounds: size)
            case .ped, .cyc:
                drawThinBox(&tc, rect: rect, colour: HUDStyle.fg.opacity(0.7))
                drawTab(&tc, track.displayID, x: rect.minX, bottom: rect.minY - 1, size: 8, weight: .medium,
                        fg: HUDStyle.fg.opacity(0.85), bg: Color.black.opacity(0.4), bounds: size)
            case .sgn, .anm:
                drawThinBox(&tc, rect: rect, colour: HUDStyle.fg.opacity(0.8))
                drawTab(&tc, "\(track.displayID) \(track.label)", x: rect.minX, bottom: rect.minY - 1, size: 8,
                        weight: .medium, fg: HUDStyle.fg, bg: HUDStyle.tab, bounds: size)
            case .obj:
                drawThinBox(&tc, rect: rect, colour: HUDStyle.fg.opacity(0.45))
                drawTab(&tc, "\(track.displayID) \(track.label)", x: rect.minX, bottom: rect.minY - 1, size: 7.5,
                        weight: .medium, fg: HUDStyle.fg.opacity(0.7), bg: Color.black.opacity(0.4), bounds: size)
            }
        }

        for callout in callouts {
            drawCallout(&context, callout: callout, rect: toView(callout.rect), size: size, now: now)
        }
    }

    // MARK: Vehicles

    private func drawVehicle(_ context: inout GraphicsContext, track: Track, rect: CGRect, now: Double, size: CGSize, plateRects: [CGRect]) {
        let isTarget = target?.trackID == track.displayID
        let texts = texts(for: track, isTarget: isTarget, now: now)
        let wide = rect.width >= 70
        var ctx = context
        if track.isCoasting { ctx.opacity *= 0.7 }

        if isTarget {
            drawBrackets(&ctx, rect: rect, colour: HUDStyle.red, width: 2)
            let c = CGPoint(x: rect.midX, y: rect.midY)
            var cross = Path()
            cross.move(to: CGPoint(x: c.x - 4, y: c.y)); cross.addLine(to: CGPoint(x: c.x + 4, y: c.y))
            cross.move(to: CGPoint(x: c.x, y: c.y - 4)); cross.addLine(to: CGPoint(x: c.x, y: c.y + 4))
            ctx.stroke(cross, with: .color(HUDStyle.red), lineWidth: 1)

            let sub = drawTab(&ctx, texts.targetSub, x: rect.minX, bottom: rect.minY - 1, size: 8.5, weight: .medium,
                              fg: HUDStyle.fg, bg: HUDStyle.tab, bounds: size)
            drawTab(&ctx, texts.targetTag, x: rect.minX, bottom: sub.minY, size: 12, weight: .bold,
                    fg: .white, bg: HUDStyle.red, bounds: size)
            var y = rect.maxY + 3
            y += drawUnder(&ctx, texts.targetTrack, x: rect.minX, y: y, fg: HUDStyle.fg, bounds: size)
            drawUnder(&ctx, texts.readout, x: rect.minX, y: y, fg: HUDStyle.fgDim, bounds: size)
        } else {
            drawBrackets(&ctx, rect: rect, colour: HUDStyle.fg, width: 1.5)
            drawTab(&ctx, texts.tab, x: rect.minX, bottom: rect.minY - 1, size: 9, weight: .medium,
                    fg: HUDStyle.fg, bg: HUDStyle.tab, bounds: size)
            if wide {
                var y = rect.maxY + 3
                if let range = texts.range { y += drawUnder(&ctx, range, x: rect.minX, y: y, fg: HUDStyle.fg, bounds: size) }
                if let line = texts.intelLine { _ = drawUnder(&ctx, line, x: rect.minX, y: y, fg: HUDStyle.fg, bounds: size) }
            }
        }

        guard showPlates else { return }
        for (i, plate) in plateRects.enumerated() where plate.width > 2 {
            if maskPlates { ctx.fill(Path(plate), with: .color(.black)) }
            ctx.stroke(Path(plate), with: .color(HUDStyle.amber), lineWidth: 1)
            if wide, i < track.plates.count {
                let label = prepare(&ctx, String(format: "PLATE %.2f", track.plates[i].confidence), size: 7.5, weight: .medium, colour: HUDStyle.amber)
                ctx.draw(label.text, at: CGPoint(x: plate.minX, y: plate.maxY + 2), anchor: .topLeading)
            }
        }
    }

    private func texts(for t: Track, isTarget: Bool, now: Double) -> OverlayCache.Texts {
        let tenths = isTarget ? Int(max(0, now - t.firstSeen) * 10) : 0
        let info = intel[t.displayID]
        let label = isTarget ? target?.label : nil
        if let c = cache.texts[t.id], c.rectTime == t.rectTime, c.metric == metric, c.isTarget == isTarget,
           c.tenths == tenths, c.intel == info, c.targetLabel == label, c.status == t.status {
            return c
        }

        var out = OverlayCache.Texts(rectTime: t.rectTime, metric: metric, isTarget: isTarget, tenths: tenths,
                                     intel: info, targetLabel: label, status: t.status)

        var tab = "\(t.displayID) \(t.label)"
        if let colour = t.colour { tab += " \(colour.rawValue)" }
        tab += String(format: " %.2f", t.confidence)
        if let status = t.status, status != .unknown { tab += " \(status.label)" }
        out.tab = tab

        if let range = t.rangeM {
            var text = Format.range(range, metric: metric)
            if let mps = t.closingMps, let closing = Format.closing(mps: mps, metric: metric) { text += " " + closing }
            out.range = text
        }
        if let info { out.intelLine = info.display }

        if isTarget, let target {
            out.targetTag = "TARGET // \(target.label)"
            var sub: [String] = []
            if let info, info.state == .resolved || info.state == .partial {
                sub.append(info.display)
            } else if !target.manual {
                sub.append(target.description.uppercased())
            }
            if let colour = t.colour { sub.append(colour.rawValue) }
            sub.append(target.manual ? "MANUAL LOCK" : "WATCHLIST MATCH")
            out.targetSub = sub.joined(separator: " // ")

            var parts: [String] = []
            if let range = t.rangeM { parts.append(Format.range(range, metric: metric)) }
            parts.append("TRK " + Format.track(now - t.firstSeen))
            parts.append(String(format: "CONF %.2f", t.confidence))
            if let mps = t.closingMps, let closing = Format.closing(mps: mps, metric: metric) { parts.append(closing) }
            out.targetTrack = parts.joined(separator: " ")
            out.readout = Format.pixelRect(t.rect, frameSize: frameSize)
            // The intel name is already in the sub line.
            out.intelLine = nil
        }

        cache.texts[t.id] = out
        return out
    }

    private func pruneCache(now: Double) {
        if cache.sizes.count > 600 { cache.sizes.removeAll(keepingCapacity: true) }
        guard now - cache.lastPrune > 2 else { return }
        cache.lastPrune = now
        let live = Set(tracks.map { $0.id })
        cache.texts = cache.texts.filter { live.contains($0.key) }
    }

    // MARK: Primitives

    private func prepare(_ context: inout GraphicsContext, _ string: String, size: CGFloat, weight: Font.Weight, colour: Color)
        -> (text: GraphicsContext.ResolvedText, size: CGSize) {
        let resolved = context.resolve(Text(string).font(HUDStyle.font(size, weight)).foregroundColor(colour))
        let key = OverlayCache.SizeKey(text: string, size: size, bold: weight == .bold)
        if let cached = cache.sizes[key] { return (resolved, cached) }
        let measured = resolved.measure(in: CGSize(width: 800, height: 60))
        cache.sizes[key] = measured
        return (resolved, measured)
    }

    /// Text tab whose bottom edge sits at `bottom`; kept inside the view. Returns the tab rect.
    @discardableResult
    private func drawTab(_ context: inout GraphicsContext, _ string: String, x: CGFloat, bottom: CGFloat, size: CGFloat,
                         weight: Font.Weight, fg: Color, bg: Color, bounds: CGSize) -> CGRect {
        guard !string.isEmpty else { return CGRect(x: x, y: bottom, width: 0, height: 0) }
        let item = prepare(&context, string, size: size, weight: weight, colour: fg)
        let padX: CGFloat = 4, padY: CGFloat = 2
        let w = item.size.width + padX * 2
        let h = item.size.height + padY * 2
        let tabX = min(max(x, 2), max(2, bounds.width - w - 2))
        let tabY = max(2, bottom - h)
        let tab = CGRect(x: tabX, y: tabY, width: w, height: h)
        context.fill(Path(tab), with: .color(bg))
        context.draw(item.text, at: CGPoint(x: tab.minX + padX, y: tab.minY + padY), anchor: .topLeading)
        return tab
    }

    /// Small line under a box. Returns the height used (including spacing).
    @discardableResult
    private func drawUnder(_ context: inout GraphicsContext, _ string: String, x: CGFloat, y: CGFloat, fg: Color, bounds: CGSize) -> CGFloat {
        guard !string.isEmpty else { return 0 }
        let item = prepare(&context, string, size: 8.5, weight: .medium, colour: fg)
        let h = item.size.height + 2
        let px = min(max(x, 2), max(2, bounds.width - item.size.width - 6))
        let bg = CGRect(x: px, y: y, width: item.size.width + 6, height: h)
        context.fill(Path(bg), with: .color(Color.black.opacity(0.5)))
        context.draw(item.text, at: CGPoint(x: bg.minX + 3, y: bg.minY + 1), anchor: .topLeading)
        return h + 1
    }

    private func drawBrackets(_ context: inout GraphicsContext, rect: CGRect, colour: Color, width: CGFloat) {
        let len = max(5, min(22, min(rect.width, rect.height) * 0.22))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))
        path.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))
        path.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))
        context.stroke(path, with: .color(colour), lineWidth: width)
    }

    private func drawThinBox(_ context: inout GraphicsContext, rect: CGRect, colour: Color) {
        context.stroke(Path(rect), with: .color(colour), lineWidth: 1)
    }

    // MARK: Scene callouts

    private func calloutColour(_ label: String) -> Color {
        let upper = label.uppercased()
        if upper.hasPrefix("NATURE") { return HUDStyle.green }
        if upper.hasPrefix("SKY") { return HUDStyle.sky }
        if upper.hasPrefix("SIGN") || upper.hasPrefix("BUILD") { return HUDStyle.amber }
        return HUDStyle.fg
    }

    private func drawCallout(_ context: inout GraphicsContext, callout: SceneCallout, rect: CGRect, size: CGSize, now: Double) {
        let alpha = max(0, min(1, (callout.expires - now) / 1.0, (now - callout.created) / 0.25 + 0.2))
        guard alpha > 0 else { return }
        var ctx = context
        ctx.opacity = alpha
        let accent = calloutColour(callout.label)

        var items: [(text: GraphicsContext.ResolvedText, size: CGSize)] = []
        items.append(prepare(&ctx, callout.label, size: 9, weight: .bold, colour: accent))
        for fact in callout.facts.prefix(2) {
            items.append(prepare(&ctx, fact, size: 8.5, weight: .medium, colour: HUDStyle.fg))
        }
        let padX: CGFloat = 7, padY: CGFloat = 5, gap: CGFloat = 2
        let w = (items.map { $0.size.width }.max() ?? 0) + padX * 2
        let h = items.reduce(padY * 2 - gap) { $0 + $1.size.height + gap }

        // Panel above the object when there is room, below otherwise.
        let above = rect.minY - h - 18 > 8
        var panel = CGRect(x: min(max(rect.minX, 6), max(6, size.width - w - 6)),
                           y: above ? rect.minY - h - 18 : rect.maxY + 18, width: w, height: h)
        panel.origin.y = min(max(panel.origin.y, 6), max(6, size.height - h - 6))

        ctx.stroke(Path(rect), with: .color(accent.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))

        let anchor = CGPoint(x: rect.midX, y: above ? rect.minY : rect.maxY)
        let from = CGPoint(x: min(max(anchor.x, panel.minX + 8), panel.maxX - 8), y: above ? panel.maxY : panel.minY)
        var leader = Path()
        leader.move(to: from)
        leader.addLine(to: anchor)
        ctx.stroke(leader, with: .color(accent.opacity(0.8)), lineWidth: 1)
        ctx.stroke(Path(ellipseIn: CGRect(x: anchor.x - 2.5, y: anchor.y - 2.5, width: 5, height: 5)),
                   with: .color(accent), lineWidth: 1)

        ctx.fill(Path(panel), with: .color(Color.black.opacity(0.62)))
        ctx.stroke(Path(panel), with: .color(accent.opacity(0.55)), lineWidth: 1)
        ctx.fill(Path(CGRect(x: panel.minX, y: panel.minY, width: 2, height: panel.height)), with: .color(accent))

        var y = panel.minY + padY
        for item in items {
            ctx.draw(item.text, at: CGPoint(x: panel.minX + padX, y: y), anchor: .topLeading)
            y += item.size.height + gap
        }
    }
}
