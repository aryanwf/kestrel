import Foundation
import CoreGraphics
import Vision

/// Mutable per-track working data. Only touched on the pipeline analysis queue.
final class TrackState {
    var track: Track
    var kf: BoxKalman
    var lifecycle: TrackLifecycle = .tentative
    /// True for tracks that are shown and analysed (not tentative, not lost).
    var confirmed: Bool { lifecycle == .confirmed }
    var labelScores: [String: Float] = [:]
    var colourVotes: [Int] = []
    var signalVotes: [SignalState] = []
    var rangeHistory: [(t: Double, r: Double)] = []
    var smoothedRange: Double?
    var smoothedClosing: Double?
    var ticks = 0
    var plateHits = 0
    var plateCounted = false
    /// Plate rects relative to the vehicle, kept forever, used for masking crops.
    var knownPlateRels: [CGRect] = []
    var lastCropRender: Double = 0
    var statusMemory = StatusMemory()
    /// Consecutive detections that were confident enough to count towards showing the box.
    var hitStreak = 0
    /// Strict display state with hysteresis.
    var displayed = false

    // Association / re-identification bookkeeping.
    var matched = false
    var consecutiveMisses = 0
    var birthTime: Double
    var gallery: [VNFeaturePrintObservation] = []
    var printInFlight = false
    var lastPrintTime = -100.0
    /// A new track waiting for its first appearance embedding, to see whether it is a lost track coming back.
    var reidPending = false

    init(track: Track, kf: BoxKalman, birthTime: Double) {
        self.track = track
        self.kf = kf
        self.birthTime = birthTime
    }
}

/// Multi-object tracker in the SORT / ByteTrack / BoT-SORT family.
///
/// * Kalman filter per track on (cx, cy, w, h) and their velocities, noise scaled by box size.
/// * Camera motion compensation: before predicting, every state is moved by the ego-motion between the two frames
///   (gyro + image registration, see `MotionCompensation.swift`), so velocities describe the object, not the phone.
/// * ByteTrack association: confident detections first (confirmed + lost tracks), then weak detections for the
///   tracks that are still unmatched (keeps tracks alive through blur and partial occlusion), then new tentative tracks.
///   Assignment is optimal (Hungarian) on a cost mixing 1 - IoU with centre distance normalised by box size, so boxes
///   that moved far between frames still match even when they no longer overlap.
/// * Lifecycle: tentative -> confirmed -> (0.5 s unmatched) lost -> removed after 2 s. Lost tracks can be revived by
///   position or, when a new track appears, by appearance (feature prints).
final class Tracker {
    var confirmHits = 3
    var tentativeMaxMisses = 3
    /// Seconds a confirmed track is still shown (coasting on ego-motion) without a match.
    var coastSeconds = 0.5
    /// Seconds a lost track is remembered for re-identification.
    var lostKeepSeconds = 2.0
    /// Detections at or above this are matched first and can start tracks.
    var highConfidence: Float = 0.35
    /// Detections below `highConfidence` and at or above this can keep existing tracks alive.
    var lowConfidence: Float = 0.10
    var minBirthConfidence: Float = 0.35
    var highMaxCost = 0.8
    var lowMaxCost = 0.55
    var lowMinIoU: CGFloat = 0.3
    /// What may be shown. Set by the pipeline before each update.
    var policy = DisplayPolicy()

    private(set) var states: [TrackState] = []
    private(set) var totals = SessionTotals()
    private(set) var lastMotion: FrameMotion?
    private(set) var revivedCount = 0
    private var nextID = 1
    private var counters: [TrackCategory: Int] = [:]
    private var lastTime: Double?
    private var lastPts: Double = 0

    // Appearance statistics: typical distance between two prints of the same track and of different tracks.
    private var posMean = 0.0
    private var posCount = 0
    private var negMean = 0.0
    private var negCount = 0

    // MARK: Classes

    static func classify(_ rawLabel: String) -> (TrackCategory, String)? {
        let name = rawLabel.lowercased().replacingOccurrences(of: "_", with: " ")
        switch name {
        case "car": return (.veh, "CAR")
        case "truck": return (.veh, "TRUCK")
        case "bus": return (.veh, "BUS")
        case "motorcycle": return (.veh, "MOTO")
        case "train": return (.veh, "TRAIN")
        case "person": return (.ped, "PERSON")
        case "bicycle": return (.cyc, "BICYCLE")
        case "traffic light": return (.sig, "SIGNAL")
        case "stop sign": return (.sgn, "STOP SIGN")
        case "parking meter": return (.sgn, "METER")
        case "fire hydrant": return (.sgn, "HYDRANT")
        case "bird", "cat", "dog", "horse", "sheep", "cow", "elephant", "bear", "zebra", "giraffe":
            return (.anm, name.uppercased())
        default:
            guard !name.isEmpty else { return nil }
            return (.obj, name.uppercased())
        }
    }

    private static let carLike: Set<String> = ["CAR", "TRUCK", "BUS"]
    /// Categories that are normally standing still, so ego-motion alone explains how they move.
    private static let staticCategories: Set<TrackCategory> = [.sgn, .sig, .obj]

    /// Extra cost for matching a detection of one class to a track of another; nil means never.
    private static func classPenalty(trackLabel: String, trackCategory: TrackCategory, label: String, category: TrackCategory) -> Double? {
        guard trackCategory == category else { return nil }
        if trackLabel == label { return 0 }
        switch category {
        case .veh: return (carLike.contains(trackLabel) && carLike.contains(label)) ? 0.08 : 0.35
        case .sgn: return 0.2
        case .obj, .anm: return 0.15
        case .ped, .cyc, .sig: return 0.3
        }
    }

    // MARK: Output

    var confirmedTracks: [Track] {
        states.compactMap { $0.lifecycle == .confirmed ? $0.track : nil }
    }

    /// Everything including tentative and lost tracks (debug overlay).
    var allTracks: [Track] { states.map { $0.track } }

    func state(id: Int) -> TrackState? {
        states.first { $0.track.id == id }
    }

    var info: TrackerInfo {
        var i = TrackerInfo()
        for s in states {
            switch s.lifecycle {
            case .confirmed: i.confirmed += 1
            case .tentative: i.tentative += 1
            case .lost: i.lost += 1
            }
        }
        return i
    }

    // MARK: Update

    private struct Item {
        let category: TrackCategory
        let label: String
        let det: Detection
    }

    /// `time` is when the frame arrived (CACurrentMediaTime), `pts` its capture time, `motion` the camera motion since
    /// the previous call, `egoSpeed` our speed in m/s.
    func update(_ detections: [Detection], time: Double, pts: Double? = nil, motion: FrameMotion? = nil, egoSpeed: Double? = nil) {
        let motionTime = pts ?? time
        let dt = lastTime.map { min(max(time - $0, 0.001), 0.5) } ?? (1.0 / 60)
        lastTime = time
        lastPts = motionTime
        lastMotion = motion

        var items: [Item] = []
        items.reserveCapacity(detections.count)
        for d in detections where d.confidence >= lowConfidence {
            if let (cat, label) = Tracker.classify(d.label) {
                items.append(Item(category: cat, label: label, det: d))
            }
        }

        for s in states {
            s.matched = false
            advance(s, dt: dt, motion: motion, egoSpeed: egoSpeed)
        }

        var itemTaken = [Bool](repeating: false, count: items.count)
        let high = items.indices.filter { items[$0].det.confidence >= highConfidence }
        let low = items.indices.filter { items[$0].det.confidence < highConfidence }

        // Stage 1: confident detections against confirmed and lost tracks.
        let pool1 = states.filter { $0.lifecycle != .tentative }
        for (si, ii) in associate(pool1, items: items, cols: high, taken: itemTaken, low: false) {
            pool1[si].matched = true
            itemTaken[ii] = true
            applyMatch(items[ii], to: pool1[si], time: time, pts: motionTime, low: false)
        }

        // Stage 2: weak detections keep confirmed tracks alive (blur, occlusion).
        let pool2 = states.filter { $0.lifecycle == .confirmed && !$0.matched }
        for (si, ii) in associate(pool2, items: items, cols: low, taken: itemTaken, low: true) {
            pool2[si].matched = true
            itemTaken[ii] = true
            applyMatch(items[ii], to: pool2[si], time: time, pts: motionTime, low: true)
        }

        // Stage 3: tentative tracks against what is left of the confident detections.
        let pool3 = states.filter { $0.lifecycle == .tentative }
        for (si, ii) in associate(pool3, items: items, cols: high, taken: itemTaken, low: false) {
            pool3[si].matched = true
            itemTaken[ii] = true
            applyMatch(items[ii], to: pool3[si], time: time, pts: motionTime, low: false)
        }

        // Unmatched tracks coast or die.
        var dead = Set<ObjectIdentifier>()
        for s in states where !s.matched {
            s.track.misses += 1
            s.consecutiveMisses += 1
            s.hitStreak = 0
            switch s.lifecycle {
            case .tentative:
                if s.consecutiveMisses >= tentativeMaxMisses || time - s.track.lastSeen > 0.2 { dead.insert(ObjectIdentifier(s)) }
                s.kf.damp(exp(-4 * dt))
            case .confirmed:
                if time - s.track.lastSeen > coastSeconds { s.lifecycle = .lost }
                s.kf.damp(exp(-3 * dt))
            case .lost:
                let c = s.kf.rect
                if time - s.track.lastSeen > lostKeepSeconds || c.midX < -0.4 || c.midX > 1.4 || c.midY < -0.4 || c.midY > 1.4 {
                    dead.insert(ObjectIdentifier(s))
                }
                s.kf.damp(exp(-6 * dt))
            }
        }
        if !dead.isEmpty { states.removeAll { dead.contains(ObjectIdentifier($0)) } }

        // Births.
        let lostCategories = Set(states.filter { $0.lifecycle == .lost && !$0.gallery.isEmpty }.map { $0.track.category })
        for ii in high where !itemTaken[ii] {
            let item = items[ii]
            let threshold: Float = item.category == .obj ? max(minBirthConfidence, 0.4) : minBirthConfidence
            guard item.det.confidence >= threshold else { continue }
            // Skip duplicate boxes on something that already has a track.
            if states.contains(where: { $0.lifecycle != .lost && $0.track.category == item.category && Tracker.iou($0.kf.rect, item.det.rect) > 0.7 }) {
                continue
            }
            let track = Track(
                id: nextID, category: item.category, number: 0, label: item.label,
                confidence: item.det.confidence, rect: item.det.rect, rectTime: time,
                velocity: .zero, firstSeen: time, lastSeen: time, hits: 1, misses: 0,
                colour: nil, signal: .unknown, rangeM: nil, closingMps: nil,
                plates: [], plateChecks: 0, bestCrop: nil
            )
            nextID += 1
            let state = TrackState(track: track, kf: BoxKalman(rect: item.det.rect), birthTime: time)
            state.labelScores[item.label] = item.det.confidence
            state.track.measured = item.det.rect
            state.reidPending = lostCategories.contains(item.category)
            states.append(state)
        }

        removeDuplicates()
        for s in states { publish(s, time: time, pts: motionTime) }
    }

    // MARK: Prediction

    private func advance(_ s: TrackState, dt: Double, motion: FrameMotion?, egoSpeed: Double?) {
        if let m = motion, m.isActive {
            s.kf.move(to: m.apply(to: s.kf.rect))
            // The ego-motion estimate is good to roughly 15 %, and worse for a big jump.
            s.kf.inflate(shift: 0.15 * m.shift, scale: 0.15 * abs(m.scale))
        }

        // Forward motion: things standing still grow as we approach. The image registration already moves everything
        // by the average growth; here the object's own range adds the difference. Without registration, use all of it.
        if let ego = egoSpeed, ego > 2, Tracker.staticCategories.contains(s.track.category),
           let z = s.track.rangeM, z > 1 {
            let g = min(ego / z, 1.2)
            var extra = g
            if let m = motion, m.visualOK, m.dt > 0.001 {
                extra = max(-0.5, min(1.0, 0.5 * (g - m.scale / m.dt)))
            }
            let k = exp(extra * dt)
            s.kf.w.p *= k
            s.kf.h.p *= k
            s.kf.x.p += (s.kf.x.p - 0.5) * (k - 1)
            s.kf.y.p += (s.kf.y.p - 0.5) * (k - 1)
        }
        s.kf.predict(dt: dt)
    }

    // MARK: Association

    /// Optimal assignment of `rows` to the detections in `cols`. Returns (row index, item index) pairs.
    private func associate(_ rows: [TrackState], items: [Item], cols: [Int], taken: [Bool], low: Bool) -> [(Int, Int)] {
        let free = cols.filter { !taken[$0] }
        guard !rows.isEmpty, !free.isEmpty else { return [] }
        let big = 1000.0
        var cost = [Double](repeating: big, count: rows.count * free.count)
        for (r, s) in rows.enumerated() {
            let pred = s.kf.rect
            for (c, ii) in free.enumerated() {
                if let v = pairCost(s, pred: pred, item: items[ii], low: low) {
                    cost[r * free.count + c] = v
                }
            }
        }
        let assignment = Hungarian.solve(cost: cost, rows: rows.count, cols: free.count)
        let limit = low ? lowMaxCost : highMaxCost
        var out: [(Int, Int)] = []
        for (r, c) in assignment.enumerated() where c >= 0 && cost[r * free.count + c] <= limit {
            out.append((r, free[c]))
        }
        return out
    }

    /// 1 - IoU mixed with centre distance (in box sizes), plus a class penalty; nil when the pair is impossible.
    private func pairCost(_ s: TrackState, pred: CGRect, item: Item, low: Bool) -> Double? {
        guard let penalty = Tracker.classPenalty(trackLabel: s.track.label, trackCategory: s.track.category,
                                                 label: item.label, category: item.category) else { return nil }
        let det = item.det.rect
        guard pred.width > 0, pred.height > 0, det.width > 0, det.height > 0 else { return nil }
        let iou = Double(Tracker.iou(pred, det))
        let mw = Double(pred.width + det.width) / 2
        let mh = Double(pred.height + det.height) / 2
        let d = hypot(Double(pred.midX - det.midX) / mw, Double(pred.midY - det.midY) / mh)
        if d > 1.2 { return nil }
        let ratio = max(Double(det.width / pred.width), Double(pred.width / det.width),
                        Double(det.height / pred.height), Double(pred.height / det.height))
        if ratio > 2.5 { return nil }
        if low {
            if iou < Double(lowMinIoU) { return nil }
        } else if iou < 0.05 && d > 0.6 {
            return nil
        }
        return 0.5 * (1 - iou) + 0.5 * min(d / 1.2, 1) + penalty
    }

    private func applyMatch(_ item: Item, to s: TrackState, time: Double, pts: Double, low: Bool) {
        let det = item.det
        let old = s.track

        // Weak detections are less precise (blur, partial boxes).
        let noise = low ? 2.5 : 1.0 + Double(max(0, 0.6 - det.confidence))
        s.kf.update(rect: det.rect, noise: noise)

        // Label vote, decayed so a class change can win over time.
        for key in Array(s.labelScores.keys) {
            s.labelScores[key] = (s.labelScores[key] ?? 0) * 0.9
        }
        s.labelScores[item.label, default: 0] += det.confidence
        if let best = s.labelScores.max(by: { $0.value < $1.value }) {
            s.track.label = best.key
        }

        s.track.confidence = old.confidence * 0.7 + det.confidence * 0.3
        s.track.lastSeen = time
        s.track.hits += 1
        s.track.misses = 0
        s.track.measured = det.rect
        s.consecutiveMisses = 0
        if det.confidence >= policy.threshold(for: s.track.category) - DisplayPolicy.hysteresis {
            s.hitStreak += 1
        } else {
            s.hitStreak = 0
        }

        switch s.lifecycle {
        case .lost:
            s.lifecycle = .confirmed
        case .tentative:
            let needed = det.confidence >= 0.6 ? max(2, confirmHits - 1) : confirmHits
            // Hold back confirmation briefly while the appearance check for a returning lost track is pending.
            let holding = s.reidPending && time - s.birthTime < 0.35
            if s.track.hits >= needed && !holding { confirm(s) }
        case .confirmed:
            break
        }
        if s.lifecycle == .confirmed && s.track.number == 0 { confirm(s) }
    }

    private func confirm(_ s: TrackState) {
        s.lifecycle = .confirmed
        s.reidPending = false
        guard s.track.number == 0 else { return }
        let n = (counters[s.track.category] ?? 0) + 1
        counters[s.track.category] = n
        s.track.number = n
        totals.add(s.track.category)
    }

    /// Copies the filter state into the public `Track`.
    private func publish(_ s: TrackState, time: Double, pts: Double) {
        s.track.rect = s.kf.rect
        s.track.rectTime = time
        s.track.motionTime = pts
        s.track.velocity = CGVector(dx: s.kf.x.v, dy: s.kf.y.v)
        let g = 0.5 * (s.kf.w.v / max(s.kf.w.p, 0.003) + s.kf.h.v / max(s.kf.h.p, 0.003))
        s.track.growth = max(-1.5, min(3, g))
        s.track.lifecycle = s.lifecycle
        updateDisplay(s, time: time)
        if s.lifecycle == .tentative && s.reidPending && time - s.birthTime >= 0.35 { s.reidPending = false }
    }

    /// Decides whether the HUD may draw this track. Strict mode needs a confirmed track with a few confident hits in a
    /// row, a smoothed confidence at the threshold (kept until it drops 0.1 below) and a box that is not tiny.
    private func updateDisplay(_ s: TrackState, time: Double) {
        let t = s.track
        s.track.strictVisibility = policy.strict

        let total = s.labelScores.values.reduce(0, +)
        let best = s.labelScores.values.max() ?? 0
        s.track.labelDominant = total <= 0 || best / total >= DisplayPolicy.labelDominance

        guard policy.strict else {
            s.displayed = false
            s.track.displayable = true
            return
        }
        guard s.lifecycle == .confirmed else {
            s.displayed = false
            s.track.displayable = false
            return
        }

        let limit = policy.threshold(for: t.category)
        let rect = s.kf.rect
        let area = rect.width * rect.height
        let minArea = policy.minArea(for: t.category)
        if s.displayed {
            if t.confidence < limit - DisplayPolicy.hysteresis || area < minArea * 0.8
                || (t.misses > 0 && time - t.lastSeen > DisplayPolicy.fadeSeconds) {
                s.displayed = false
            }
        } else if s.hitStreak >= DisplayPolicy.minHits && t.misses == 0 && t.confidence >= limit && area >= minArea {
            s.displayed = true
        }
        s.track.displayable = s.displayed
    }

    /// Two confirmed tracks on the same thing: keep the older one.
    private func removeDuplicates() {
        var drop = Set<ObjectIdentifier>()
        for i in 0..<states.count {
            let a = states[i]
            guard a.lifecycle == .confirmed, !drop.contains(ObjectIdentifier(a)) else { continue }
            for j in (i + 1)..<max(i + 1, states.count) {
                let b = states[j]
                guard b.lifecycle == .confirmed, !drop.contains(ObjectIdentifier(b)),
                      a.track.category == b.track.category, Tracker.iou(a.kf.rect, b.kf.rect) > 0.85 else { continue }
                drop.insert(ObjectIdentifier(a.track.hits >= b.track.hits ? b : a))
            }
        }
        if !drop.isEmpty { states.removeAll { drop.contains(ObjectIdentifier($0)) } }
    }

    // MARK: Appearance (re-identification)

    /// Tracks that want a new appearance embedding, most urgent first. They are marked in flight; report back with
    /// `receivePrint` (or `cancelPrint` if the crop could not be submitted).
    func nextPrintRequests(max count: Int, time: Double) -> [(id: Int, rect: CGRect)] {
        var picks: [(TrackState, Int)] = []
        for s in states where !s.printInFlight && s.lifecycle != .lost && s.track.misses == 0 && s.track.category != .sig {
            let r = s.kf.rect
            guard r.width * r.height >= 0.0012, r.width < 0.95 else { continue }
            if s.reidPending {
                picks.append((s, 0))
            } else if s.gallery.isEmpty && s.track.hits >= 2 {
                picks.append((s, 1))
            } else if time - s.lastPrintTime > 0.8 && s.lifecycle == .confirmed {
                picks.append((s, 2))
            }
        }
        picks.sort { a, b in
            a.1 != b.1 ? a.1 < b.1 : a.0.lastPrintTime < b.0.lastPrintTime
        }
        var out: [(id: Int, rect: CGRect)] = []
        for (s, _) in picks.prefix(count) {
            s.printInFlight = true
            s.lastPrintTime = time
            out.append((s.track.id, s.kf.rect))
        }
        return out
    }

    func cancelPrint(id: Int) {
        state(id: id)?.printInFlight = false
    }

    /// Stores an embedding. For a new track this may revive a lost track instead.
    func receivePrint(id: Int, observation: VNFeaturePrintObservation?, time: Double) {
        guard let s = state(id: id) else { return }
        s.printInFlight = false
        guard let obs = observation else {
            s.reidPending = false
            return
        }

        // Calibrate what "same" and "different" distances look like on this device and model.
        if let last = s.gallery.last, let d = FeaturePrint.distance(last, obs) {
            posCount += 1
            posMean += (Double(d) - posMean) / Double(min(posCount, 30))
        }
        var negatives = 0
        for other in states where other !== s && other.track.category == s.track.category && other.lifecycle == .confirmed {
            guard negatives < 2, let g = other.gallery.last, let d = FeaturePrint.distance(g, obs) else { continue }
            negatives += 1
            negCount += 1
            negMean += (Double(d) - negMean) / Double(min(negCount, 60))
        }

        if s.reidPending && s.lifecycle == .tentative {
            s.reidPending = false
            if let lost = reviveCandidate(for: s, obs: obs) {
                merge(lost, with: s, obs: obs, time: time)
                return
            }
        }
        s.gallery.append(obs)
        if s.gallery.count > 4 { s.gallery.removeFirst() }
        s.track.featurePrint = obs
    }

    private func reviveCandidate(for t: TrackState, obs: VNFeaturePrintObservation) -> TrackState? {
        guard posCount >= 3, negCount >= 4, negMean > posMean * 1.15 else { return nil }
        let threshold = Float(posMean + 0.5 * (negMean - posMean))
        var best: (TrackState, Float)?
        var second = Float.infinity
        let tr = t.kf.rect
        for l in states where l.lifecycle == .lost && l.track.category == t.track.category && !l.gallery.isEmpty {
            let lr = l.kf.rect
            let d = hypot(Double(lr.midX - tr.midX) / Double(max(lr.width, tr.width)),
                          Double(lr.midY - tr.midY) / Double(max(lr.height, tr.height)))
            guard d < 4 else { continue }
            guard let dist = l.gallery.compactMap({ FeaturePrint.distance($0, obs) }).min() else { continue }
            if let b = best {
                if dist < b.1 {
                    second = b.1
                    best = (l, dist)
                } else {
                    second = min(second, dist)
                }
            } else {
                best = (l, dist)
            }
        }
        if let (l, d) = best, d < threshold, second > d * 1.1 { return l }
        return nil
    }

    private func merge(_ lost: TrackState, with t: TrackState, obs: VNFeaturePrintObservation, time: Double) {
        lost.kf = t.kf
        lost.lifecycle = .confirmed
        lost.matched = true
        lost.consecutiveMisses = 0
        lost.track.misses = 0
        lost.track.lastSeen = t.track.lastSeen
        lost.track.hits += t.track.hits
        lost.track.measured = t.track.measured
        lost.track.confidence = t.track.confidence
        for (k, v) in t.labelScores { lost.labelScores[k, default: 0] += v }
        if let best = lost.labelScores.max(by: { $0.value < $1.value }) { lost.track.label = best.key }
        lost.gallery.append(obs)
        if lost.gallery.count > 4 { lost.gallery.removeFirst() }
        lost.track.featurePrint = obs
        lost.printInFlight = false
        lost.lastPrintTime = time
        states.removeAll { $0 === t }
        revivedCount += 1
        publish(lost, time: lastTime ?? time, pts: lastPts)
    }

    /// Best live or lost track whose appearance matches `observation`, for re-acquiring a target. Smaller distance is
    /// closer; compare with `typicalDistances`.
    func bestMatch(for observation: VNFeaturePrintObservation, category: TrackCategory? = nil,
                   excluding: Set<Int> = []) -> (id: Int, distance: Float)? {
        var best: (Int, Float)?
        for s in states where !excluding.contains(s.track.id) && s.lifecycle != .tentative {
            if let category, s.track.category != category { continue }
            guard let d = s.gallery.compactMap({ FeaturePrint.distance($0, observation) }).min() else { continue }
            if best == nil || d < best!.1 { best = (s.track.id, d) }
        }
        return best.map { (id: $0.0, distance: $0.1) }
    }

    /// Running averages of the feature-print distance between two looks at the same track (`same`) and between
    /// different tracks (`different`). Nil until enough samples exist.
    var typicalDistances: (same: Double, different: Double)? {
        posCount >= 3 && negCount >= 4 ? (posMean, negMean) : nil
    }

    // MARK: Helpers

    /// Counts a plate for a vehicle once (called by the pipeline).
    func countPlate() {
        totals.plates += 1
    }

    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        if inter.isNull || inter.isEmpty { return 0 }
        let ia = inter.width * inter.height
        let union = a.width * a.height + b.width * b.height - ia
        return union > 0 ? ia / union : 0
    }
}
