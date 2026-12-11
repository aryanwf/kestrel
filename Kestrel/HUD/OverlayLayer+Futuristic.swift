import SwiftUI
import QuartzCore

extension OverlayLayer {

    private static let chipPadX: CGFloat = 9
    private static let chipPadY: CGFloat = 5
    private static let chipDotSpace: CGFloat = 13
    private static let chipDetailGap: CGFloat = 8

    func viewPoint(_ p: SIMD2<Double>) -> CGPoint {
        let raw = CGPoint(x: cache.origin.x + CGFloat(p.x) * cache.shown.width,
                          y: cache.origin.y + CGFloat(p.y) * cache.shown.height)
        return follow?.apply(raw) ?? raw
    }

    func drawFuturisticTrack(_ context: inout GraphicsContext, _ d: DisplayTrack, rect: CGRect, colour: Color, now: Double) {
        let category = d.track.category
        if category == .veh || category == .ped || category == .cyc {
            drawTrail(&context, d, colour: colour, now: now)
            if category == .veh { drawPathHint(&context, d, rect: rect, colour: colour) }
        }

        let confidence = min(max((Double(d.track.confidence) - 0.3) / 0.6, 0), 1)
        let progress = min(max(d.drawIn, 0), 1.4)
        let arm = TargetFrame.armLength(rect) * CGFloat(0.8 + 0.2 * confidence) * CGFloat(progress)
        let radius = Self.radius(rect, 9)
        let outline = Self.path(rect, radius: radius)
        let settle = min(max(d.drawIn, 0), 1)

        context.fill(outline, with: .color(colour.opacity(0.035 * settle)))
        context.stroke(outline, with: .color(colour.opacity(0.11 * settle)), lineWidth: 0.75)

        let brackets = TargetFrame.brackets(rect, arm: arm, radius: radius)
        let opacity = 0.62 + 0.38 * confidence
        context.stroke(brackets, with: .color(colour.opacity(0.10)),
                       style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
        context.stroke(brackets, with: .color(colour.opacity(0.20)),
                       style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        context.stroke(brackets, with: .color(colour.opacity(opacity)),
                       style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        if d.flash > 0.01 {
            context.stroke(brackets, with: .color(Color.white.opacity(0.7 * d.flash)),
                           style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
    }

    private func drawTrail(_ context: inout GraphicsContext, _ d: DisplayTrack, colour: Color, now: Double) {
        guard options.trails, d.moving > 0.02, d.state.trailCount >= 3, d.track.misses == 0 else { return }
        var path = Path()
        var first: CGPoint?
        for index in 0..<d.state.trailCount {
            let sample = d.state.trailSample(index)
            guard now - sample.time < 0.5 else { continue }
            let point = viewPoint(sample.point)
            if first == nil {
                first = point
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        guard let first else { return }
        let head = viewPoint(SIMD2<Double>(Double(d.rect.midX), Double(d.rect.midY)))
        guard hypot(head.x - first.x, head.y - first.y) > 6 else { return }
        path.addLine(to: head)
        let fade = Gradient(colors: [colour.opacity(0), colour.opacity(0.5 * d.moving)])
        context.stroke(path, with: .linearGradient(fade, startPoint: first, endPoint: head),
                       style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
    }

    private func drawPathHint(_ context: inout GraphicsContext, _ d: DisplayTrack, rect: CGRect, colour: Color) {
        guard options.trails, d.moving > 0.5, d.track.misses == 0 else { return }
        let velocity = d.state.velocity
        let zoom = follow?.zoom ?? 1
        let dx = velocity.dx * cache.shown.width * zoom * 0.8
        let dy = velocity.dy * cache.shown.height * zoom * 0.8
        let length = hypot(dx, dy)
        guard length > 16 else { return }
        let reach = min(length, 90)
        let start = CGPoint(x: rect.midX, y: rect.maxY - rect.height * 0.06)
        let end = CGPoint(x: start.x + dx / length * reach, y: start.y + dy / length * reach)
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        let fade = Gradient(colors: [colour.opacity(0.7 * d.moving), colour.opacity(0)])
        context.stroke(path, with: .linearGradient(fade, startPoint: start, endPoint: end),
                       style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [0.1, 6]))
    }

    func queueChip(_ context: inout GraphicsContext, _ d: DisplayTrack, texts: OverlayCache.Texts, base: CGRect,
                   opacity: Double, dot: Color?, bounds: CGSize, now: Double) {
        guard !texts.chip.isEmpty else { return }
        let label = d.state.label(key: texts.chip, text: texts.chip, now: now)
        let detail = base.width >= 36 ? d.state.throttled(1, texts.distance, now: now) : nil

        let weight: Double
        switch d.track.category {
        case .veh: weight = 30
        case .ped, .cyc: weight = 20
        default: weight = 10
        }
        let area = Double(base.width * base.height) / Double(max(1, bounds.width * bounds.height))
        let size = chipSize(&context, title: label.current, previous: label.previous, mix: label.mix, detail: detail)
        cache.requests.append(OverlayCache.LabelRequest(
            id: d.track.id, priority: weight + min(1, area), base: base, slide: d.tabSlide, title: label.current,
            previous: label.previous, mix: label.mix, second: detail, dot: dot, opacity: opacity, size: size,
            futuristic: true, tint: dot ?? HUDFamily(d.track).colour))
    }

    func queueLockLabel(_ context: inout GraphicsContext, lock: TargetLockState, base: CGRect, bounds: CGSize, now: Double) {
        let track = lock.linkedTrackID.flatMap { id in tracks.first { $0.id == id } }
        let title: String
        var distance: String?
        if let track {
            let texts = texts(for: track, now: now)
            title = texts.chip
            distance = texts.distance
        } else if let watch = lock.watchLabel, !watch.isEmpty {
            title = DisplayText.sentence(watch)
        } else {
            title = DisplayText.className(lock.label, lock.category ?? .obj)
        }
        if distance == nil, let range = lock.rangeM { distance = Format.distance(range, metric: Settings.isMetric) }
        guard !title.isEmpty else { return }
        let size = chipSize(&context, title: title, previous: nil, mix: 1, detail: distance)
        cache.requests.append(OverlayCache.LabelRequest(
            id: -lock.id, priority: 1000, base: base, slide: 0, title: title, previous: nil, mix: 1, second: distance,
            dot: nil, opacity: HUDEase.out((now - lock.acquiredAt) / 0.4), size: size, futuristic: true, tint: HUDStyle.lock))
    }

    private func chipSize(_ context: inout GraphicsContext, title: String, previous: String?, mix: Double, detail: String?) -> CGSize {
        let item = measure(&context, title, size: HUDStyle.sizeLabel, weight: .semibold)
        var textWidth = item.width
        if let previous, !previous.isEmpty {
            let old = measure(&context, previous, size: HUDStyle.sizeLabel, weight: .semibold)
            textWidth = old.width + (item.width - old.width) * CGFloat(mix)
        }
        var width = Self.chipPadX * 2 + Self.chipDotSpace + textWidth
        if let detail, !detail.isEmpty {
            width += Self.chipDetailGap + measure(&context, detail, size: HUDStyle.sizeSecond, weight: .regular).width
        }
        return CGSize(width: width, height: item.height + Self.chipPadY * 2)
    }

    func renderChip(_ context: inout GraphicsContext, tab: CGRect, request r: OverlayCache.LabelRequest) {
        let item = prepare(&context, r.title, size: HUDStyle.sizeLabel, weight: .semibold, colour: .white)
        let old = r.previous.flatMap { $0.isEmpty ? nil : prepare(&context, $0, size: HUDStyle.sizeLabel, weight: .semibold, colour: .white) }
        let detail = r.second.flatMap {
            $0.isEmpty ? nil : prepare(&context, $0, size: HUDStyle.sizeSecond, weight: .regular, colour: Color.white.opacity(0.6))
        }

        let shape = Path(roundedRect: tab, cornerRadius: min(10, tab.height / 2.4), style: .continuous)
        context.fill(shape, with: .color(Color.black.opacity(0.32)))
        context.fill(shape, with: .linearGradient(
            Gradient(colors: [Color.white.opacity(0.20), Color.white.opacity(0.03)]),
            startPoint: CGPoint(x: tab.minX, y: tab.minY), endPoint: CGPoint(x: tab.minX, y: tab.maxY)))
        context.stroke(shape, with: .linearGradient(
            Gradient(colors: [Color.white.opacity(0.45), Color.white.opacity(0.07)]),
            startPoint: CGPoint(x: tab.minX, y: tab.minY), endPoint: CGPoint(x: tab.maxX, y: tab.maxY)), lineWidth: 0.75)

        let dotCentre = CGPoint(x: tab.minX + Self.chipPadX + 3, y: tab.midY)
        context.fill(Path(ellipseIn: CGRect(x: dotCentre.x - 5.5, y: dotCentre.y - 5.5, width: 11, height: 11)),
                     with: .color(r.tint.opacity(0.22)))
        context.fill(Path(ellipseIn: CGRect(x: dotCentre.x - 2.5, y: dotCentre.y - 2.5, width: 5, height: 5)),
                     with: .color(r.tint))

        let at = CGPoint(x: tab.minX + Self.chipPadX + Self.chipDotSpace, y: tab.minY + Self.chipPadY)
        if let old, r.mix < 1 {
            var fadeOut = context
            fadeOut.opacity = context.opacity * (1 - r.mix)
            fadeOut.draw(old.text, at: at, anchor: .topLeading)
            var fadeIn = context
            fadeIn.opacity = context.opacity * r.mix
            fadeIn.draw(item.text, at: at, anchor: .topLeading)
        } else {
            context.draw(item.text, at: at, anchor: .topLeading)
        }
        if let detail {
            context.draw(detail.text, at: CGPoint(x: tab.maxX - Self.chipPadX, y: tab.minY + Self.chipPadY), anchor: .topTrailing)
        }
    }

    func drawLeader(_ context: inout GraphicsContext, tab: CGRect, box: CGRect, index: Int, tint: Color) {
        guard index < 2 else { return }
        let anchorX = min(max(tab.minX + 12, box.minX + 5), max(box.minX + 5, box.maxX - 5))
        let fromX = min(max(anchorX, tab.minX + 6), tab.maxX - 6)
        let from: CGPoint
        let to: CGPoint
        if index == 0 {
            guard tab.maxY < box.minY - 2 else { return }
            from = CGPoint(x: fromX, y: tab.maxY)
            to = CGPoint(x: anchorX, y: box.minY)
        } else {
            guard tab.minY > box.maxY + 2 else { return }
            from = CGPoint(x: fromX, y: tab.minY)
            to = CGPoint(x: anchorX, y: box.maxY)
        }
        var line = Path()
        line.move(to: from)
        line.addLine(to: to)
        let fade = Gradient(colors: [tint.opacity(0.15), tint.opacity(0.75)])
        context.stroke(line, with: .linearGradient(fade, startPoint: from, endPoint: to),
                       style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
        context.fill(Path(ellipseIn: CGRect(x: to.x - 1.8, y: to.y - 1.8, width: 3.6, height: 3.6)), with: .color(tint))
    }

    func drawFuturisticLock(_ context: inout GraphicsContext, lock: TargetLockState, rect: CGRect, now: Double) {
        let colour = HUDStyle.lock
        let core = HUDStyle.lockCore
        let age = max(0, now - lock.acquiredAt)
        let breath = 0.5 + 0.5 * sin(now * 2.6)

        if lock.phase == .searching {
            drawReacquiring(&context, rect: rect, now: now, breath: breath)
            return
        }

        let ease = HUDEase.out(min(age / 0.55, 1))
        var ctx = context
        ctx.opacity = 0.25 + 0.75 * ease

        if options.silhouette, let outline = lock.silhouette, now - outline.time < 1.2 {
            drawSilhouette(&ctx, outline: outline, rect: rect, age: age, now: now)
        }

        let reticle = TargetFrame.scaled(rect, 1 + 0.6 * CGFloat(1 - ease))
        let radius = Self.radius(reticle, 10)
        let brackets = TargetFrame.brackets(reticle, arm: TargetFrame.armLength(reticle) * 1.2, radius: radius)
        ctx.stroke(brackets, with: .color(colour.opacity(0.07 + 0.06 * breath)),
                   style: StrokeStyle(lineWidth: 9, lineCap: .round, lineJoin: .round))
        ctx.stroke(brackets, with: .color(colour.opacity(0.22)),
                   style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round))
        ctx.stroke(brackets, with: .color(core.opacity(0.95)),
                   style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
        ctx.stroke(Self.path(reticle, radius: radius), with: .color(colour.opacity(0.16)), lineWidth: 0.75)
        ctx.stroke(TargetFrame.sideTicks(reticle, length: 5, gap: 5 + 5 * CGFloat(1 - ease)), with: .color(colour.opacity(0.75)),
                   style: StrokeStyle(lineWidth: 1.2, lineCap: .round))

        if age > 0.3, age < 0.9 {
            let p = (age - 0.3) / 0.6
            var ring = context
            ring.opacity = context.opacity * (1 - p) * 0.5
            let grown = rect.insetBy(dx: -CGFloat(p) * 22, dy: -CGFloat(p) * 22)
            ring.stroke(Self.path(grown, radius: Self.radius(grown, 10) + CGFloat(p) * 10), with: .color(colour), lineWidth: 1.4)
        }
    }

    private func drawSilhouette(_ context: inout GraphicsContext, outline: SilhouetteOutline, rect: CGRect, age: Double, now: Double) {
        if cache.silhouetteLock != outline.lockID || cache.silhouetteTime != outline.time {
            var path = Path()
            var index = 0
            while index + 1 < outline.segments.count {
                path.move(to: outline.segments[index])
                path.addLine(to: outline.segments[index + 1])
                index += 2
            }
            cache.silhouettePath = path
            cache.silhouetteLock = outline.lockID
            cache.silhouetteTime = outline.time
        }
        let fadeIn = min(max((age - 0.2) / 0.4, 0), 1)
        let fadeOut = 1 - min(max((now - outline.time - 0.6) / 0.6, 0), 1)
        var ctx = context
        ctx.opacity = context.opacity * fadeIn * fadeOut
        guard ctx.opacity > 0.02 else { return }

        let mapped = cache.silhouettePath.applying(
            CGAffineTransform(a: rect.width, b: 0, c: 0, d: rect.height, tx: rect.minX, ty: rect.minY))
        ctx.stroke(mapped, with: .color(HUDStyle.lock.opacity(0.10)),
                   style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round))
        ctx.stroke(mapped, with: .color(HUDStyle.lock.opacity(0.24)),
                   style: StrokeStyle(lineWidth: 3.6, lineCap: .round, lineJoin: .round))
        ctx.stroke(mapped, with: .color(HUDStyle.lockCore.opacity(0.95)),
                   style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
    }

    private func drawReacquiring(_ context: inout GraphicsContext, rect: CGRect, now: Double, breath: Double) {
        let colour = HUDStyle.lock
        func ring(_ offset: Double) {
            let p = (now * 0.7 + offset).truncatingRemainder(dividingBy: 1)
            let grown = TargetFrame.scaled(rect, 0.82 + 0.4 * CGFloat(p))
            var ctx = context
            ctx.opacity = context.opacity * (1 - p) * 0.55
            ctx.stroke(Self.path(grown, radius: Self.radius(grown, 12)), with: .color(colour), lineWidth: 1.4)
        }
        ring(0)
        ring(0.5)

        var ctx = context
        ctx.opacity = context.opacity * (0.35 + 0.3 * breath)
        let brackets = TargetFrame.brackets(rect, arm: TargetFrame.armLength(rect), radius: Self.radius(rect, 10))
        ctx.stroke(brackets, with: .color(colour.opacity(0.2)),
                   style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
        ctx.stroke(brackets, with: .color(colour),
                   style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
    }
}
