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
        var policy = DisplayPolicy()

        var tab = ""
        /// Everything in `tab` except the confidence digits; a change here crossfades the tab.
        var tabKey = ""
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

    /// Lock strings, rebuilt about 10 times a second.
    struct LockTexts {
        var key = ""
        var tag = ""
        var sub = ""
        var track = ""
        var readout = ""
        /// Vehicle ID detail lines: `GEN C6 // 2005-13`, spec, `ALT: ...`.
        var details: [String] = []
    }

    var texts: [Int: Texts] = [:]
    var sizes: [SizeKey: CGSize] = [:]
    var lastPrune = 0.0
    var lockTexts = LockTexts()
}

/// Draws tracks over an aspect-fill camera preview, redrawn every display frame with boxes
/// extrapolated from each track's velocity so they glide between detections.
struct OverlayLayer: View {
    let tracks: [Track]
    /// Pixel size of the upright frame the normalized rects refer to.
    let frameSize: CGSize
    /// Vehicle intel by `Track.displayID`, from `IntelService`.
    var intel: [String: VehicleIntel] = [:]
    var callouts: [SceneCallout] = []
    /// Live lock state, read every display frame so the target box follows the 60 Hz lock tracker.
    var lockSource: (() -> TargetLockState?)?
    var lockIdents: [Int: TargetIdent] = [:]
    var metric = Settings.isMetric
    var showPlates = Settings.showPlates
    var maskPlates = Settings.maskPlates
    var policy = DisplayPolicy.current

    @State private var cache = OverlayCache()
    @State private var animator = HUDAnimator()
    @StateObject private var clock = HUDClock()

    var body: some View {
        // Redrawn on every display refresh by the display link; boxes are smoothed and timed by `HUDAnimator`.
        let now = clock.time > 0 ? clock.time : CACurrentMediaTime()
        Canvas { context, size in
            let token = PerfStats.shared.begin(.hud)
            draw(&context, size: size, now: now)
            PerfStats.shared.end(token)
        }
        .allowsHitTesting(false)
        .onAppear { clock.start() }
        .onDisappear { clock.stop() }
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
        animator.isVisible = { $0.isVisible(at: now) }
        let px = 1 / max(1, context.environment.displayScale)
        func snap(_ v: CGFloat) -> CGFloat { (v / px).rounded() * px }
        // Edges on whole device pixels, after smoothing, so a resting box does not shimmer between pixels.
        func snapped(_ r: CGRect) -> CGRect {
            let x0 = snap(r.minX), y0 = snap(r.minY), x1 = snap(r.maxX), y1 = snap(r.maxY)
            return CGRect(x: x0, y: y0, width: max(px, x1 - x0), height: max(px, y1 - y0))
        }
        let visible = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60)
        let lock = lockSource?()
        if lock == nil { animator.clearLock() }
        // The lock draws its own box for the track it follows.
        let lockedID = lock?.phase == .locked ? lock?.linkedTrackID : nil

        for d in animator.update(tracks: tracks, now: now) {
            let track = d.track
            let base = snapped(toView(d.rect))
            guard base.intersects(visible) else { continue }
            if track.id == lockedID, track.category != .veh { continue }
            // Boxes that lost their detection fade out instead of vanishing.
            let fade = d.alpha * track.opacity(at: now)
            guard fade > 0.02 else { continue }
            var tc = context
            tc.opacity = fade
            let rect = snapped(Self.scaled(base, d.scale))
            switch track.category {
            case .veh:
                // Plates sit on the smoothed vehicle box, so they move with it.
                let plates = track.plates.map { p in
                    toView(CGRect(x: d.rect.minX + p.relRect.minX * d.rect.width, y: d.rect.minY + p.relRect.minY * d.rect.height,
                                  width: p.relRect.width * d.rect.width, height: p.relRect.height * d.rect.height))
                }
                drawVehicle(&tc, d: d, rect: rect, tabRect: base, now: now, size: size, plateRects: plates,
                            hideBox: track.id == lockedID)
            case .sig:
                let colour = HUDStyle.signalColour(track.signal)
                drawThinBox(&tc, rect: rect, colour: colour, flash: d.flash)
                let text = track.signal == .unknown ? track.displayID : "\(track.displayID) \(track.signal.rawValue)"
                drawTrackTab(&tc, d, key: text, text: text, rect: base, size: 8, weight: .medium, fg: colour,
                             bg: Color.black.opacity(0.55), bounds: size, now: now)
            case .ped, .cyc:
                drawThinBox(&tc, rect: rect, colour: HUDStyle.fg.opacity(0.7), flash: d.flash)
                drawTrackTab(&tc, d, key: track.displayID, text: track.displayID, rect: base, size: 8, weight: .medium,
                             fg: HUDStyle.fg.opacity(0.85), bg: Color.black.opacity(0.4), bounds: size, now: now)
            case .sgn, .anm:
                drawThinBox(&tc, rect: rect, colour: HUDStyle.fg.opacity(0.8), flash: d.flash)
                let text = shortTab(track)
                drawTrackTab(&tc, d, key: text, text: text, rect: base, size: 8, weight: .medium, fg: HUDStyle.fg,
                             bg: HUDStyle.tab, bounds: size, now: now)
            case .obj:
                drawThinBox(&tc, rect: rect, colour: HUDStyle.fg.opacity(0.45), flash: d.flash)
                let text = shortTab(track)
                drawTrackTab(&tc, d, key: text, text: text, rect: base, size: 7.5, weight: .medium,
                             fg: HUDStyle.fg.opacity(0.7), bg: Color.black.opacity(0.4), bounds: size, now: now)
            }
        }

        for callout in callouts where !policy.strict || callout.confidence >= Double(policy.threshold) {
            drawCallout(&context, callout: callout, rect: toView(callout.rect), size: size, now: now)
        }

        if let lock {
            drawLock(&context, lock: lock, size: size, now: now, toView: { snapped(toView($0)) })
        }
    }

    private static func scaled(_ r: CGRect, _ k: CGFloat) -> CGRect {
        guard abs(k - 1) > 0.001 else { return r }
        return CGRect(x: r.midX - r.width * k / 2, y: r.midY - r.height * k / 2, width: r.width * k, height: r.height * k)
    }

    /// Tab for a thin-box track: eases in after the brackets, crossfades when the text changes.
    private func drawTrackTab(_ context: inout GraphicsContext, _ d: DisplayTrack, key: String, text: String, rect: CGRect,
                              size: CGFloat, weight: Font.Weight, fg: Color, bg: Color, bounds: CGSize, now: Double) {
        var ctx = context
        ctx.opacity = context.opacity * d.tabAlpha
        let label = d.state.label(key: key, text: text, now: now)
        drawTab(&ctx, label.current, x: rect.minX, bottom: rect.minY - 1 + d.tabSlide, size: size, weight: weight, fg: fg, bg: bg,
                bounds: bounds, previous: label.previous, mix: label.mix)
    }

    // MARK: Vehicles

    private func drawVehicle(_ context: inout GraphicsContext, d: DisplayTrack, rect: CGRect, tabRect: CGRect, now: Double,
                             size: CGSize, plateRects: [CGRect], hideBox: Bool = false) {
        let track = d.track
        let texts = texts(for: track, isTarget: false, now: now)
        let wide = rect.width >= 70
        var ctx = context
        if track.isCoasting { ctx.opacity *= 0.7 }

        if hideBox {
            // The target lock draws the box and tag for this vehicle.
        } else {
            drawBrackets(&ctx, rect: rect, colour: HUDStyle.fg, width: 1.5, arm: d.arm)
            if d.flash > 0.01 {
                var flashCtx = ctx
                flashCtx.opacity = ctx.opacity * d.flash * 0.35
                flashCtx.stroke(Path(rect), with: .color(HUDStyle.fg), lineWidth: 1)
            }
            var tabCtx = ctx
            tabCtx.opacity = ctx.opacity * d.tabAlpha
            let label = d.state.label(key: texts.tabKey, text: texts.tab, now: now)
            drawTab(&tabCtx, label.current, x: tabRect.minX, bottom: tabRect.minY - 1 + d.tabSlide, size: 9, weight: .medium,
                    fg: HUDStyle.fg, bg: HUDStyle.tab, bounds: size, previous: label.previous, mix: label.mix)
            if wide {
                var y = tabRect.maxY + 3
                if let range = d.state.throttled(1, texts.range, now: now) {
                    y += drawUnder(&tabCtx, range, x: tabRect.minX, y: y, fg: HUDStyle.fg, bounds: size)
                }
                if let line = d.state.throttled(2, texts.intelLine, now: now) {
                    _ = drawUnder(&tabCtx, line, x: tabRect.minX, y: y, fg: HUDStyle.fg, bounds: size)
                }
            }
        }

        guard showPlates else { return }
        for (i, plate) in plateRects.enumerated() where plate.width > 2 {
            if maskPlates { ctx.fill(Path(plate), with: .color(.black)) }
            // Strict mode draws a plate box only when the plate detector itself is confident.
            if policy.strict, i < track.plates.count, track.plates[i].confidence < policy.threshold(for: .veh) { continue }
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
        let label: String? = nil
        if let c = cache.texts[t.id], c.rectTime == t.rectTime, c.metric == metric, c.isTarget == isTarget,
           c.tenths == tenths, c.intel == info, c.targetLabel == label, c.status == t.status, c.policy == policy {
            return c
        }

        var out = OverlayCache.Texts(rectTime: t.rectTime, metric: metric, isTarget: isTarget, tenths: tenths,
                                     intel: info, targetLabel: label, status: t.status, policy: policy)

        var key = t.displayID
        if let name = t.shownLabel(policy) { key += " \(name)" }
        if let colour = t.colour { key += " \(colour.rawValue)" }
        var tab = key + String(format: " %.2f", t.confidence)
        if let status = t.status, status != .unknown {
            tab += " \(status.label)"
            key += " \(status.label)"
        }
        out.tab = tab
        out.tabKey = key

        if let range = t.rangeM, !policy.strict || t.rangeStable {
            var text = Format.range(range, metric: metric)
            if let mps = t.closingMps, let closing = Format.closing(mps: mps, metric: metric) { text += " " + closing }
            out.range = text
        }
        if let info { out.intelLine = info.shownBoxLine(policy) }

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

    /// Tab text for non-vehicle boxes: category number plus the class name when the class vote is clear.
    private func shortTab(_ track: Track) -> String {
        guard let name = track.shownLabel(policy) else { return track.displayID }
        return "\(track.displayID) \(name)"
    }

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
                         weight: Font.Weight, fg: Color, bg: Color, bounds: CGSize,
                         previous: String? = nil, mix: Double = 1) -> CGRect {
        guard !string.isEmpty else { return CGRect(x: x, y: bottom, width: 0, height: 0) }
        let item = prepare(&context, string, size: size, weight: weight, colour: fg)
        let old = previous.flatMap { $0.isEmpty ? nil : prepare(&context, $0, size: size, weight: weight, colour: fg) }
        let padX: CGFloat = 4, padY: CGFloat = 2
        // While text crossfades the tab grows or shrinks to the new width instead of jumping.
        var textWidth = item.size.width
        if let old { textWidth = old.size.width + (item.size.width - old.size.width) * CGFloat(mix) }
        let w = textWidth + padX * 2
        let h = item.size.height + padY * 2
        let px = 1 / max(1, context.environment.displayScale)
        let tabX = ((min(max(x, 2), max(2, bounds.width - w - 2))) / px).rounded() * px
        let tabY = (max(2, bottom - h) / px).rounded() * px
        let tab = CGRect(x: tabX, y: tabY, width: w, height: h)
        context.fill(Path(tab), with: .color(bg))
        let at = CGPoint(x: tab.minX + padX, y: tab.minY + padY)
        if let old, mix < 1 {
            var fadeOut = context
            fadeOut.opacity = context.opacity * (1 - mix)
            fadeOut.draw(old.text, at: at, anchor: .topLeading)
            var fadeIn = context
            fadeIn.opacity = context.opacity * mix
            fadeIn.draw(item.text, at: at, anchor: .topLeading)
        } else {
            context.draw(item.text, at: at, anchor: .topLeading)
        }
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

    private func drawBrackets(_ context: inout GraphicsContext, rect: CGRect, colour: Color, width: CGFloat, dash: [CGFloat] = [],
                              arm: CGFloat = 1) {
        let len = max(5, min(22, min(rect.width, rect.height) * 0.22)) * arm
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
        context.stroke(path, with: .color(colour), style: StrokeStyle(lineWidth: width, dash: dash))
    }

    private func drawThinBox(_ context: inout GraphicsContext, rect: CGRect, colour: Color, flash: Double = 0) {
        context.stroke(Path(rect), with: .color(colour), lineWidth: 1)
        if flash > 0.01 {
            var ctx = context
            ctx.opacity = context.opacity * flash * 0.35
            ctx.stroke(Path(rect.insetBy(dx: -1, dy: -1)), with: .color(HUDStyle.fg), lineWidth: 1)
        }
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

// MARK: - Target lock

extension OverlayLayer {
    /// Strongest styling in the HUD: red brackets that zoom in on acquire, centre cross, tag, readouts. Dashed and
    /// pulsing while searching, an edge arrow when the target is outside the view.
    func drawLock(_ context: inout GraphicsContext, lock: TargetLockState, size: CGSize, now: Double,
                  toView: (CGRect) -> CGRect) {
        guard lock.phase != .lost else { return }
        let rect = toView(animator.smoothedLockRect(lock, now: now))
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        let texts = lockTexts(for: lock, now: now)

        guard CGRect(origin: .zero, size: size).insetBy(dx: -2, dy: -2).contains(centre) else {
            drawEdgeArrow(&context, centre: centre, size: size, tag: texts.tag)
            return
        }

        var ctx = context
        if lock.phase == .searching {
            ctx.opacity = 0.55 + 0.45 * (0.5 + 0.5 * sin(now * 9))
            drawBrackets(&ctx, rect: rect, colour: HUDStyle.red, width: 2, dash: [5, 3])
            drawTab(&ctx, texts.sub, x: rect.minX, bottom: rect.minY - 1, size: 8.5, weight: .medium,
                    fg: HUDStyle.fg, bg: HUDStyle.tab, bounds: size)
            return
        }

        // Lock-on: brackets zoom in from 1.6x to 1x over 200 ms, on the same cubic ease-out as the track boxes.
        let k = min(1, max(0, (now - lock.acquiredAt) / 0.2))
        let ease = HUDEase.out(k)
        let zoom = CGFloat(1.6 - 0.6 * ease)
        let boxed = CGRect(x: centre.x - rect.width * zoom / 2, y: centre.y - rect.height * zoom / 2,
                           width: rect.width * zoom, height: rect.height * zoom)
        ctx.opacity = 0.35 + 0.65 * ease
        drawBrackets(&ctx, rect: boxed, colour: HUDStyle.red, width: 2)

        var cross = Path()
        cross.move(to: CGPoint(x: centre.x - 5, y: centre.y)); cross.addLine(to: CGPoint(x: centre.x + 5, y: centre.y))
        cross.move(to: CGPoint(x: centre.x, y: centre.y - 5)); cross.addLine(to: CGPoint(x: centre.x, y: centre.y + 5))
        ctx.stroke(cross, with: .color(HUDStyle.red), lineWidth: 1)

        let sub = drawTab(&ctx, texts.sub, x: boxed.minX, bottom: boxed.minY - 1, size: 8.5, weight: .medium,
                          fg: HUDStyle.fg, bg: HUDStyle.tab, bounds: size)
        drawTab(&ctx, texts.tag, x: boxed.minX, bottom: sub.minY, size: 12, weight: .bold,
                fg: .white, bg: HUDStyle.red, bounds: size)
        var y = boxed.maxY + 3
        y += drawUnder(&ctx, texts.track, x: boxed.minX, y: y, fg: HUDStyle.fg, bounds: size)
        y += drawUnder(&ctx, texts.readout, x: boxed.minX, y: y, fg: HUDStyle.fgDim, bounds: size)
        for line in texts.details { y += drawUnder(&ctx, line, x: boxed.minX, y: y, fg: HUDStyle.fg, bounds: size) }
    }

    private func lockTexts(for lock: TargetLockState, now: Double) -> OverlayCache.LockTexts {
        let info = lock.linkedDisplayID.flatMap { intel[$0] }
        let ident = lockIdents[lock.id].flatMap { $0.confidence >= 0.4 ? $0 : nil }
        let key = "\(lock.id)|\(lock.phase.rawValue)|\(lock.linkedDisplayID ?? "")|\(lock.watchLabel ?? "")|"
            + "\(ident?.label ?? "")|\(info?.shownDisplay(policy) ?? "")|\(info?.shownDetailLines(policy).joined(separator: "/") ?? "")|\(policy.strict)|\(policy.idThreshold)|\(Int(now * 10))|\(metric)"
        if cache.lockTexts.key == key { return cache.lockTexts }

        var out = OverlayCache.LockTexts()
        out.key = key

        if lock.phase == .searching {
            out.tag = "TARGET // REACQUIRING"
            let elapsed = max(0, now - (lock.searchingSince ?? now))
            out.sub = "\(lock.idText) // SEARCHING " + String(format: "%.1fS", elapsed)
            cache.lockTexts = out
            return out
        }

        let name = lock.watchLabel ?? lock.linkedDisplayID ?? ident?.label ?? "OBJECT"
        out.tag = "TARGET // \(name)"

        var sub: [String] = [lock.idText]
        if let id = lock.linkedDisplayID, id != name { sub.append(id) }
        if let info, info.passes(policy) {
            sub.append(info.shownDisplay(policy))
        } else if let ident {
            if ident.label != name { sub.append(ident.label) }
            if !ident.detail.isEmpty { sub.append(ident.detail) }
        }
        if let id = lock.linkedTrackID, let colour = tracks.first(where: { $0.id == id })?.colour {
            sub.append(colour.rawValue)
        }
        sub.append(lock.origin == .watchlist ? "WATCHLIST MATCH" : "MANUAL LOCK")
        out.sub = sub.joined(separator: " // ")

        var parts: [String] = []
        parts.append(lock.rangeM.map { Format.range($0, metric: metric) } ?? "RNG~ --")
        parts.append("TRK " + Format.track(now - lock.startedAt))
        parts.append(String(format: "CONF %.2f", lock.confidence))
        if let mps = lock.closingMps, let closing = Format.closing(mps: mps, metric: metric) { parts.append(closing) }
        out.track = parts.joined(separator: " ")
        out.readout = Format.pixelRect(lock.rect, frameSize: frameSize)
        if let info, info.state == .resolved || policy.strict { out.details = info.shownDetailLines(policy) }

        cache.lockTexts = out
        return out
    }

    /// Arrow on the screen edge pointing at a target outside the view.
    private func drawEdgeArrow(_ context: inout GraphicsContext, centre: CGPoint, size: CGSize, tag: String) {
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        let dx = centre.x - middle.x
        let dy = centre.y - middle.y
        let inset: CGFloat = 26
        let sx = abs(dx) > 0.001 ? (size.width / 2 - inset) / abs(dx) : .infinity
        let sy = abs(dy) > 0.001 ? (size.height / 2 - inset) / abs(dy) : .infinity
        let s = min(sx, sy)
        guard s.isFinite else { return }
        let pos = CGPoint(x: middle.x + dx * s, y: middle.y + dy * s)

        var arrow = Path()
        arrow.move(to: CGPoint(x: 14, y: 0))
        arrow.addLine(to: CGPoint(x: -8, y: -9))
        arrow.addLine(to: CGPoint(x: -8, y: 9))
        arrow.closeSubpath()
        let transform = CGAffineTransform(rotationAngle: atan2(dy, dx)).concatenating(CGAffineTransform(translationX: pos.x, y: pos.y))
        context.fill(arrow.applying(transform), with: .color(HUDStyle.red))
        drawTab(&context, tag, x: pos.x - 40, bottom: pos.y - 14, size: 8.5, weight: .bold,
                fg: .white, bg: HUDStyle.red, bounds: size)
    }
}
