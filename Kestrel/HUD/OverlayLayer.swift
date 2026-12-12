import SwiftUI
import QuartzCore

final class OverlayCache {
    struct Texts {
        var rectTime: Double
        var intel: VehicleIntel?
        var policy = DisplayPolicy()

        var title = ""

        var key = ""

        var second: String?

        var chip = ""
        var distance: String?
    }

    struct SizeKey: Hashable {
        let text: String
        let size: CGFloat
        let weight: Int
    }

    struct LabelRequest {
        var id: Int
        var priority: Double
        var base: CGRect
        var slide: CGFloat
        var title: String
        var previous: String?
        var mix: Double
        var second: String?
        var dot: Color?
        var opacity: Double
        var size: CGSize
        var futuristic = false
        var tint = Color.white
    }

    struct LabelSlot {
        var index: Int
        var alpha: Double
        var rect: CGRect
    }

    var texts: [Int: Texts] = [:]
    var sizes: [SizeKey: CGSize] = [:]
    var lastPrune = 0.0

    var requests: [LabelRequest] = []
    var placed: [CGRect] = []
    var slots: [Int: LabelSlot] = [:]
    var lastPlace = 0.0
    var insets = UIEdgeInsets.zero

    var origin = CGPoint.zero
    var shown = CGSize.zero
    var silhouettePath = Path()
    var silhouetteTime = 0.0
    var silhouetteLock = -1
}

struct OverlayLayer: View {
    let tracks: [Track]

    let frameSize: CGSize

    var intel: [String: VehicleIntel] = [:]
    var callouts: [SceneCallout] = []

    var lockSource: (() -> TargetLockState?)?
    var showPlates = Settings.showPlates
    var maskPlates = Settings.maskPlates
    var policy = DisplayPolicy.current
    var follow: FollowCamera?
    var ar: ARModel?

    @State var cache = OverlayCache()
    @State var animator = HUDAnimator()
    @StateObject private var clock = HUDClock()

    var body: some View {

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

    private func draw(_ context: inout GraphicsContext, size: CGSize, now: Double) {
        guard frameSize.width > 0, frameSize.height > 0 else { return }

        let scale = max(size.width / frameSize.width, size.height / frameSize.height)
        let shown = CGSize(width: frameSize.width * scale, height: frameSize.height * scale)
        let origin = CGPoint(x: (size.width - shown.width) / 2, y: (size.height - shown.height) / 2)

        func toView(_ r: CGRect) -> CGRect {
            let rect = CGRect(
                x: origin.x + r.minX * shown.width,
                y: origin.y + r.minY * shown.height,
                width: r.width * shown.width,
                height: r.height * shown.height
            )
            return follow?.apply(rect) ?? rect
        }

        let anchoring = ar?.overlayContext(now: now)
        func anchored(_ rect: CGRect, id: Int) -> CGRect {
            guard let anchoring, anchoring.blend > 0.001,
                  let placement = ar?.locator.placement(of: id, pose: anchoring.pose, now: now) else { return rect }
            let k = CGFloat(anchoring.blend)
            let target = placement.rect
            return CGRect(x: rect.minX + (target.minX - rect.minX) * k, y: rect.minY + (target.minY - rect.minY) * k,
                          width: rect.width + (target.width - rect.width) * k, height: rect.height + (target.height - rect.height) * k)
        }

        cache.origin = origin
        cache.shown = shown
        pruneCache(now: now)
        animator.isVisible = { $0.isVisible(at: now) }
        let displayTracks = animator.update(tracks: tracks, now: now)
        let futuristic = options.style == .futuristic
        let px = 1 / max(1, context.environment.displayScale)
        func snap(_ v: CGFloat) -> CGFloat { (v / px).rounded() * px }

        func snapped(_ r: CGRect) -> CGRect {
            let x0 = snap(r.minX), y0 = snap(r.minY), x1 = snap(r.maxX), y1 = snap(r.maxY)
            return CGRect(x: x0, y: y0, width: max(px, x1 - x0), height: max(px, y1 - y0))
        }
        let visible = CGRect(origin: .zero, size: size).insetBy(dx: -60, dy: -60)
        let lock = lockSource?()
        if lock == nil { animator.clearLock() }

        let lockedID = lock?.phase == .locked ? lock?.linkedTrackID : nil

        var lockView: CGRect?
        if let lock, lock.phase != .lost {
            var lockRect = animator.smoothedLockRect(lock, now: now)
            if let linked = lock.linkedTrackID { lockRect = anchored(lockRect, id: linked) }
            lockView = snapped(toView(lockRect))
        }

        for d in displayTracks {
            let track = d.track
            let base = snapped(toView(anchored(d.rect, id: track.id)))
            guard base.intersects(visible) else { continue }
            if track.id == lockedID, track.category != .veh { continue }

            let fade = d.alpha * track.opacity(at: now)
            guard fade > 0.02 else { continue }
            var tc = context
            tc.opacity = fade
            if track.isCoasting { tc.opacity *= 0.7 }
            let rect = snapped(Self.scaled(base, d.scale))
            let hidden = track.id == lockedID

            switch track.category {
            case .veh:
                drawBox(&tc, d, rect: rect, colour: HUDStyle.boxVehicle, hidden: hidden, now: now)
                if !hidden {

                    queueLabel(&tc, d, base: base, wide: rect.width >= 70, dot: nil, emphasis: 1, bounds: size, now: now)
                }

                let plates = track.plates.map { p in
                    toView(CGRect(x: d.rect.minX + p.relRect.minX * d.rect.width, y: d.rect.minY + p.relRect.minY * d.rect.height,
                                  width: p.relRect.width * d.rect.width, height: p.relRect.height * d.rect.height))
                }
                drawPlates(&tc, track: track, plates: plates)
            case .sig:
                let colour = HUDStyle.signalColour(track.signal)
                drawBox(&tc, d, rect: rect, colour: colour, now: now)
                queueLabel(&tc, d, base: base, wide: false, dot: track.signal == .unknown ? nil : colour, emphasis: 1, bounds: size, now: now)
            case .ped, .cyc:
                drawBox(&tc, d, rect: rect, colour: HUDStyle.boxPerson, now: now)
                queueLabel(&tc, d, base: base, wide: false, dot: nil, emphasis: 1, bounds: size, now: now)
            case .sgn:
                drawBox(&tc, d, rect: rect, colour: HUDStyle.boxSign, now: now)
                queueLabel(&tc, d, base: base, wide: false, dot: nil, emphasis: 0.9, bounds: size, now: now)
            case .anm, .obj:
                drawBox(&tc, d, rect: rect, colour: HUDStyle.boxObject, now: now)
                queueLabel(&tc, d, base: base, wide: false, dot: nil, emphasis: 0.7, bounds: size, now: now)
            }
        }

        if futuristic, let lock, lock.phase == .locked, let rect = lockView,
           CGRect(origin: .zero, size: size).contains(CGPoint(x: rect.midX, y: rect.midY)) {
            queueLockLabel(&context, lock: lock, base: rect, bounds: size, now: now)
        }

        placeLabels(&context, size: size, now: now)

        for callout in callouts where !policy.strict || callout.confidence >= Double(policy.threshold) {
            drawCallout(&context, callout: callout, rect: toView(callout.rect), size: size, now: now)
        }

        if let lock, let lockView {
            drawLock(&context, lock: lock, rect: lockView, size: size, now: now)
        }
    }

    var options: HUDOptions { animator.options }

    private static func scaled(_ r: CGRect, _ k: CGFloat) -> CGRect {
        guard abs(k - 1) > 0.001 else { return r }
        return CGRect(x: r.midX - r.width * k / 2, y: r.midY - r.height * k / 2, width: r.width * k, height: r.height * k)
    }

    static func radius(_ rect: CGRect, _ base: CGFloat = HUDStyle.boxRadius) -> CGFloat {
        max(1, min(base, min(rect.width, rect.height) / 3))
    }

    static func path(_ rect: CGRect, radius: CGFloat? = nil) -> Path {
        Path(roundedRect: rect, cornerRadius: radius ?? Self.radius(rect), style: .continuous)
    }

    private func drawBox(_ context: inout GraphicsContext, _ d: DisplayTrack, rect: CGRect, colour: Color,
                         hidden: Bool = false, now: Double) {
        guard !hidden else { return }
        if options.style == .futuristic {
            let tint = d.track.category == .sig ? colour : HUDFamily(d.track).colour
            drawFuturisticTrack(&context, d, rect: rect, colour: tint, now: now)
            return
        }
        context.stroke(Self.path(rect), with: .color(colour), lineWidth: HUDStyle.boxLine)
        if d.flash > 0.01 {
            var ctx = context
            ctx.opacity = context.opacity * d.flash * 0.35
            ctx.stroke(Self.path(rect.insetBy(dx: -2, dy: -2), radius: Self.radius(rect) + 2), with: .color(.white), lineWidth: 1)
        }
    }

    private func drawPlates(_ context: inout GraphicsContext, track: Track, plates: [CGRect]) {
        guard showPlates else { return }
        for (i, plate) in plates.enumerated() where plate.width > 2 {
            if maskPlates { context.fill(Path(plate), with: .color(.black)) }

            if policy.strict, i < track.plates.count, track.plates[i].confidence < policy.threshold(for: .veh) { continue }
            context.stroke(Self.path(plate, radius: 2), with: .color(HUDStyle.boxPlate), lineWidth: 1)
        }
    }

    private func queueLabel(_ context: inout GraphicsContext, _ d: DisplayTrack, base: CGRect, wide: Bool, dot: Color?,
                            emphasis: Double, bounds: CGSize, now: Double) {
        let texts = texts(for: d.track, now: now)
        guard !texts.title.isEmpty else { return }
        let opacity = context.opacity * d.tabAlpha * emphasis
        guard opacity > 0.01 else { return }
        if options.style == .futuristic {
            queueChip(&context, d, texts: texts, base: base, opacity: opacity, dot: dot, bounds: bounds, now: now)
            return
        }
        let label = d.state.label(key: texts.key, text: texts.title, now: now)
        let second = wide ? d.state.throttled(1, texts.second, now: now) : nil

        let weight: Double
        switch d.track.category {
        case .veh: weight = 30
        case .ped, .cyc: weight = 20
        default: weight = 10
        }
        let area = Double(base.width * base.height) / Double(max(1, bounds.width * bounds.height))
        let labelSize = pillSize(&context, title: label.current, previous: label.previous, mix: label.mix, second: second, dot: dot)
        cache.requests.append(OverlayCache.LabelRequest(
            id: d.track.id, priority: weight + min(1, area), base: base, slide: d.tabSlide, title: label.current,
            previous: label.previous, mix: label.mix, second: second, dot: dot, opacity: opacity, size: labelSize))
    }

    private func placeLabels(_ context: inout GraphicsContext, size: CGSize, now: Double) {
        let count = cache.requests.count
        guard count > 0 else { return }
        defer { cache.requests.removeAll(keepingCapacity: true) }

        let dt = cache.lastPlace > 0 ? min(0.1, max(0, now - cache.lastPlace)) : 1.0 / 60
        cache.lastPlace = now
        let blend = min(1, dt * 14)

        var i = 1
        while i < count {
            let item = cache.requests[i]
            var j = i - 1
            while j >= 0, cache.requests[j].priority < item.priority {
                cache.requests[j + 1] = cache.requests[j]
                j -= 1
            }
            cache.requests[j + 1] = item
            i += 1
        }

        cache.placed.removeAll(keepingCapacity: true)
        let px = 1 / max(1, context.environment.displayScale)
        let minX: CGFloat = 2
        let minY = max(2, cache.insets.top)
        let maxX = size.width - 2
        let maxY = size.height - max(2, cache.insets.bottom)

        for r in cache.requests {
            let w = r.size.width, h = r.size.height
            let gap: CGFloat = r.futuristic ? 13 : 2
            func candidate(_ k: Int) -> CGRect {
                var x = r.base.minX + (r.futuristic ? 4 : 0)
                var y: CGFloat
                switch k {
                case 0: y = r.base.minY - gap - h
                case 1: y = r.base.maxY + gap
                case 2: x += 3; y = r.base.minY + 3
                default: x += 3; y = r.base.maxY - 3 - h
                }
                y += r.slide
                x = min(max(x, minX), max(minX, maxX - w))
                y = min(max(y, minY), max(minY, maxY - h))
                return CGRect(x: (x / px).rounded() * px, y: (y / px).rounded() * px, width: w, height: h)
            }
            func isFree(_ rect: CGRect) -> Bool {
                for other in cache.placed where other.intersects(rect) { return false }
                return true
            }

            let old = cache.slots[r.id]
            var chosen: (index: Int, rect: CGRect)?
            if let old {
                let rect = candidate(old.index)
                if isFree(rect) { chosen = (old.index, rect) }
            }
            if chosen == nil {
                for k in 0..<4 where k != old?.index {
                    let rect = candidate(k)
                    if isFree(rect) { chosen = (k, rect); break }
                }
            }

            if let chosen {
                cache.placed.append(chosen.rect.insetBy(dx: -2, dy: -1))
                let alpha = old.map { $0.alpha + (1 - $0.alpha) * blend } ?? 1
                cache.slots[r.id] = OverlayCache.LabelSlot(index: chosen.index, alpha: alpha, rect: chosen.rect)
                drawQueued(&context, r, tab: chosen.rect, index: chosen.index, alpha: alpha)
            } else if let old {

                let alpha = old.alpha * (1 - blend)
                cache.slots[r.id] = OverlayCache.LabelSlot(index: old.index, alpha: alpha, rect: old.rect)
                if alpha > 0.02 { drawQueued(&context, r, tab: old.rect, index: old.index, alpha: alpha) }
            } else {
                cache.slots[r.id] = OverlayCache.LabelSlot(index: 0, alpha: 0, rect: .zero)
            }
        }
    }

    private func drawQueued(_ context: inout GraphicsContext, _ r: OverlayCache.LabelRequest, tab: CGRect, index: Int, alpha: Double) {
        guard alpha > 0.02 else { return }
        var ctx = context
        ctx.opacity = r.opacity * alpha
        if r.futuristic {
            drawLeader(&ctx, tab: tab, box: r.base, index: index, tint: r.tint)
            renderChip(&ctx, tab: tab, request: r)
            return
        }
        renderPill(&ctx, tab: tab, title: r.title, previous: r.previous, mix: r.mix, second: r.second, dot: r.dot)
    }

    func texts(for t: Track, now: Double) -> OverlayCache.Texts {
        let info = intel[t.displayID]
        if let c = cache.texts[t.id], c.rectTime == t.rectTime, c.intel == info, c.policy == policy { return c }

        var out = OverlayCache.Texts(rectTime: t.rectTime, intel: info, policy: policy)
        let name = DisplayText.className(t.shownLabel(policy), t.category)
        out.key = name
        out.title = name
        switch t.category {
        case .veh, .ped, .cyc:
            out.title = name + " \(Int((t.confidence * 100).rounded()))%"
        case .sig:
            if t.signal != .unknown {
                out.key = name + " · " + DisplayText.sentence(t.signal.rawValue)
                out.title = out.key
            }
        default:
            break
        }
        if t.category == .veh, let info { out.second = info.carTitle(policy) }

        out.chip = out.second.flatMap { $0.isEmpty ? nil : $0 } ?? out.key
        if let range = t.rangeM, t.rangeStable {
            out.distance = Format.distance(range, metric: Settings.isMetric)
        }
        if let metres = ar?.locator.distance(of: t.id) {
            out.distance = Format.distance(Double(metres), metric: Settings.isMetric)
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
        cache.slots = cache.slots.filter { $0.key < 0 || live.contains($0.key) }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        cache.insets = scene?.keyWindow?.safeAreaInsets ?? .zero
    }

    func prepare(_ context: inout GraphicsContext, _ string: String, size: CGFloat, weight: Font.Weight, colour: Color)
        -> (text: GraphicsContext.ResolvedText, size: CGSize) {
        let resolved = context.resolve(Text(string).font(HUDStyle.font(size, weight)).foregroundColor(colour))
        let key = OverlayCache.SizeKey(text: string, size: size, weight: weight == .semibold ? 1 : (weight == .bold ? 2 : 0))
        if let cached = cache.sizes[key] { return (resolved, cached) }
        let measured = resolved.measure(in: CGSize(width: 800, height: 60))
        cache.sizes[key] = measured
        return (resolved, measured)
    }

    @discardableResult
    private func drawPill(_ context: inout GraphicsContext, title: String, previous: String? = nil, mix: Double = 1,
                          second: String? = nil, dot: Color? = nil, x: CGFloat, bottom: CGFloat, bounds: CGSize) -> CGRect {
        guard !title.isEmpty else { return CGRect(x: x, y: bottom, width: 0, height: 0) }
        let fit = pillSize(&context, title: title, previous: previous, mix: mix, second: second, dot: dot)
        let px = 1 / max(1, context.environment.displayScale)
        let tabX = ((min(max(x, 2), max(2, bounds.width - fit.width - 2))) / px).rounded() * px
        let tabY = (max(2, bottom - fit.height) / px).rounded() * px
        let tab = CGRect(x: tabX, y: tabY, width: fit.width, height: fit.height)
        renderPill(&context, tab: tab, title: title, previous: previous, mix: mix, second: second, dot: dot)
        return tab
    }

    func measure(_ context: inout GraphicsContext, _ string: String, size: CGFloat, weight: Font.Weight) -> CGSize {
        let key = OverlayCache.SizeKey(text: string, size: size, weight: weight == .semibold ? 1 : (weight == .bold ? 2 : 0))
        if let cached = cache.sizes[key] { return cached }
        let resolved = context.resolve(Text(string).font(HUDStyle.font(size, weight)).foregroundColor(.white))
        let measured = resolved.measure(in: CGSize(width: 800, height: 60))
        cache.sizes[key] = measured
        return measured
    }

    private static let padX: CGFloat = 7
    private static let padY: CGFloat = 4

    private func pillSize(_ context: inout GraphicsContext, title: String, previous: String?, mix: Double,
                          second: String?, dot: Color?) -> CGSize {
        let item = measure(&context, title, size: HUDStyle.sizeLabel, weight: .semibold)
        let old = previous.flatMap { $0.isEmpty ? nil : measure(&context, $0, size: HUDStyle.sizeLabel, weight: .semibold) }
        let sub = second.flatMap { $0.isEmpty ? nil : measure(&context, $0, size: HUDStyle.sizeSecond, weight: .regular) }
        let dotSpace: CGFloat = dot == nil ? 0 : 13
        var textWidth = item.width
        if let old { textWidth = old.width + (item.width - old.width) * CGFloat(mix) }
        let w = max(textWidth + dotSpace, sub?.width ?? 0) + Self.padX * 2
        let h = item.height + (sub.map { $0.height + 1 } ?? 0) + Self.padY * 2
        return CGSize(width: w, height: h)
    }

    private func renderPill(_ context: inout GraphicsContext, tab: CGRect, title: String, previous: String?, mix: Double,
                            second: String?, dot: Color?) {
        let item = prepare(&context, title, size: HUDStyle.sizeLabel, weight: .semibold, colour: .white)
        let old = previous.flatMap { $0.isEmpty ? nil : prepare(&context, $0, size: HUDStyle.sizeLabel, weight: .semibold, colour: .white) }
        let sub = second.flatMap { $0.isEmpty ? nil : prepare(&context, $0, size: HUDStyle.sizeSecond, weight: .regular, colour: Color.white.opacity(0.85)) }
        let padX = Self.padX, padY = Self.padY
        let dotSpace: CGFloat = dot == nil ? 0 : 13
        context.fill(Path(roundedRect: tab, cornerRadius: 7, style: .continuous), with: .color(HUDStyle.pill))

        let textX = tab.minX + padX + dotSpace
        if let dot {
            context.fill(Path(ellipseIn: CGRect(x: tab.minX + padX, y: tab.minY + padY + item.size.height / 2 - 4, width: 8, height: 8)),
                         with: .color(dot))
        }
        let at = CGPoint(x: textX, y: tab.minY + padY)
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
        if let sub {
            context.draw(sub.text, at: CGPoint(x: tab.minX + padX, y: tab.minY + padY + item.size.height + 1), anchor: .topLeading)
        }
    }

    private func drawCallout(_ context: inout GraphicsContext, callout: SceneCallout, rect: CGRect, size: CGSize, now: Double) {
        let alpha = max(0, min(1, (callout.expires - now) / 1.0, (now - callout.created) / 0.25 + 0.2))
        guard alpha > 0 else { return }
        var ctx = context
        ctx.opacity = alpha
        ctx.stroke(Self.path(rect), with: .color(HUDStyle.boxObject), lineWidth: 1)
        let facts = callout.facts.prefix(2).map { DisplayText.sentence($0) }.joined(separator: " · ")
        drawPill(&ctx, title: DisplayText.plain(callout.label), second: facts.isEmpty ? nil : facts, x: rect.minX, bottom: rect.minY - 2, bounds: size)
    }
}

extension OverlayLayer {

    func drawLock(_ context: inout GraphicsContext, lock: TargetLockState, rect: CGRect, size: CGSize, now: Double) {
        guard lock.phase != .lost else { return }
        let centre = CGPoint(x: rect.midX, y: rect.midY)

        guard CGRect(origin: .zero, size: size).insetBy(dx: -2, dy: -2).contains(centre) else {
            drawEdgeArrow(&context, centre: centre, size: size)
            return
        }

        if options.style == .futuristic {
            drawFuturisticLock(&context, lock: lock, rect: rect, now: now)
            return
        }

        var ctx = context
        if lock.phase == .searching {
            ctx.opacity = 0.55 + 0.45 * (0.5 + 0.5 * sin(now * 9))
            ctx.stroke(Self.path(rect), with: .color(HUDStyle.accent),
                       style: StrokeStyle(lineWidth: HUDStyle.boxLine + 0.5, lineCap: .round, dash: [6, 5]))
            return
        }

        let k = min(1, max(0, (now - lock.acquiredAt) / 0.2))
        let ease = HUDEase.out(k)
        let zoom = CGFloat(1.25 - 0.25 * ease)
        let boxed = CGRect(x: centre.x - rect.width * zoom / 2, y: centre.y - rect.height * zoom / 2,
                           width: rect.width * zoom, height: rect.height * zoom)
        ctx.opacity = 0.35 + 0.65 * ease
        ctx.stroke(Self.path(boxed.insetBy(dx: -3, dy: -3), radius: Self.radius(boxed) + 3), with: .color(HUDStyle.accent.opacity(0.22)), lineWidth: 6)
        ctx.stroke(Self.path(boxed), with: .color(HUDStyle.accent), lineWidth: HUDStyle.lockLine)
    }

    private func drawEdgeArrow(_ context: inout GraphicsContext, centre: CGPoint, size: CGSize) {
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        let dx = centre.x - middle.x
        let dy = centre.y - middle.y
        let inset: CGFloat = 30
        let sx = abs(dx) > 0.001 ? (size.width / 2 - inset) / abs(dx) : .infinity
        let sy = abs(dy) > 0.001 ? (size.height / 2 - inset) / abs(dy) : .infinity
        let s = min(sx, sy)
        guard s.isFinite else { return }
        let pos = CGPoint(x: middle.x + dx * s, y: middle.y + dy * s)

        var chevron = Path()
        chevron.move(to: CGPoint(x: -4, y: -8))
        chevron.addLine(to: CGPoint(x: 4, y: 0))
        chevron.addLine(to: CGPoint(x: -4, y: 8))
        let transform = CGAffineTransform(rotationAngle: atan2(dy, dx)).concatenating(CGAffineTransform(translationX: pos.x, y: pos.y))
        context.fill(Path(ellipseIn: CGRect(x: pos.x - 15, y: pos.y - 15, width: 30, height: 30)), with: .color(HUDStyle.pill))
        context.stroke(chevron.applying(transform), with: .color(HUDStyle.accent),
                       style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
    }
}
