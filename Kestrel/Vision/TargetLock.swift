import Foundation
import CoreGraphics
import CoreImage
import CoreVideo
import Vision
import QuartzCore

// MARK: - Public types

enum LockPhase: String {
    case locked = "LOCKED"
    case searching = "SEARCHING"
    case lost = "LOST"
}

enum LockOrigin {
    case manual
    case watchlist
}

/// What the single-target lock knows right now. All rects are normalized (0...1), top-left origin, relative to the
/// upright camera frame. `rect` is valid at `rectTime` (CACurrentMediaTime clock).
struct TargetLockState {
    let id: Int
    var rect: CGRect
    var rectTime: Double
    /// Centre velocity in frame units per second.
    var velocity: CGVector
    var phase: LockPhase
    var confidence: Float
    var origin: LockOrigin
    /// Watchlist label when the lock was created by a watchlist match.
    var watchLabel: String?
    /// Multi-object track currently matched to the lock, if any.
    var linkedTrackID: Int?
    var linkedDisplayID: String?
    var category: TrackCategory?
    /// Short class label such as CAR (only when linked to a track at some point).
    var label: String?
    var startedAt: Double
    /// Last time the lock was acquired or re-acquired (drives the lock-on animation).
    var acquiredAt: Double
    var searchingSince: Double?
    /// Reference crop (at most 384 px), refreshed while the lock is healthy and kept after the lock is lost.
    var referenceCrop: CGImage?
    var cropVersion = 0
    var rangeM: Double?
    var closingMps: Double?
    /// Average cost of one tracking frame in milliseconds, and the Vision tracking level in use.
    var trackMs: Double = 0
    var accurate = true
    /// Capture time of the frame `rect` was measured on (EgoMotion clock). 0 until the first measured frame.
    var motionTime: Double = 0
    /// Centre velocity of the target itself, with the camera's motion taken out (frame units per second).
    var ownVelocity: CGVector = .zero

    var idText: String { "LCK " + Format.pad(id) }

    /// Rect at time `t`, for drawing between camera frames. The target's own motion (capped to 0.25 s ahead), then the
    /// camera's ego-motion since the frame the box was measured on, so a fixed object stays under the brackets while
    /// the phone moves.
    func predictedRect(at t: Double) -> CGRect {
        guard phase != .lost else { return rect }
        guard motionTime > 0 else {
            let dt = CGFloat(min(max(t - rectTime, 0), 0.05))
            return rect.offsetBy(dx: velocity.dx * dt, dy: velocity.dy * dt)
        }
        let elapsed = min(max(t - motionTime, 0), 0.25)
        guard elapsed > 0 else { return rect }
        let dt = CGFloat(elapsed)
        let moved = rect.offsetBy(dx: ownVelocity.dx * dt, dy: ownVelocity.dy * dt)
        let warped = EgoMotion.shared.warp(moved, from: motionTime, elapsed: elapsed)
        guard warped.midX.isFinite, warped.midY.isFinite, warped.width > 0, warped.height > 0 else { return moved }
        return warped
    }
}

/// Where a lost target is likely to be. Swappable so camera motion compensation can replace the velocity guess.
struct LockKinematics {
    var rect: CGRect
    var time: Double
    var velocity: CGVector
}

protocol LockMotionModel {
    func predict(_ k: LockKinematics, at time: Double) -> (rect: CGRect, velocity: CGVector)
}

/// Constant velocity that fades out, so a lost target drifts on for a moment instead of flying away.
struct VelocityMotionModel: LockMotionModel {
    var decay = 1.2

    func predict(_ k: LockKinematics, at time: Double) -> (rect: CGRect, velocity: CGVector) {
        let dt = max(0, time - k.time)
        let fade = exp(-decay * dt)
        let travel = CGFloat((1 - fade) / decay)
        let rect = k.rect.offsetBy(dx: k.velocity.dx * travel, dy: k.velocity.dy * travel)
        return (rect, CGVector(dx: k.velocity.dx * CGFloat(fade), dy: k.velocity.dy * CGFloat(fade)))
    }
}

/// Uses the gyro and image registration from `EgoMotion`: the target is carried along with the scene as the phone
/// moves (exact for street furniture), plus whatever motion it had of its own at the moment it was lost.
struct CameraCompensatedMotion: LockMotionModel {
    var fallback = VelocityMotionModel()

    func predict(_ k: LockKinematics, at time: Double) -> (rect: CGRect, velocity: CGVector) {
        let elapsed = max(0, time - k.time)
        let ego = EgoMotion.shared
        let probe = 0.05
        let probed = ego.warp(k.rect, from: k.time, elapsed: probe)
        let warped = ego.warp(k.rect, from: k.time, elapsed: elapsed)
        guard probed.midX.isFinite, probed.midY.isFinite, warped.midX.isFinite, warped.midY.isFinite,
              warped.width > 0, warped.height > 0 else { return fallback.predict(k, at: time) }

        // The part of the apparent velocity that is not the camera's.
        let cameraX = (probed.midX - k.rect.midX) / CGFloat(probe)
        let cameraY = (probed.midY - k.rect.midY) / CGFloat(probe)
        let own = CGVector(dx: min(max(k.velocity.dx - cameraX, -1.5), 1.5), dy: min(max(k.velocity.dy - cameraY, -1.5), 1.5))
        return fallback.predict(LockKinematics(rect: warped, time: k.time, velocity: own), at: time)
    }
}
// MARK: - Tracker

/// Single-target lock that follows one object at camera frame rate.
///
/// Per frame it runs a Vision object tracker on its own queue (`process`). Each detector pass the pipeline calls
/// `fuse`, which corrects the tracker with the multi-object tracker's tighter box. If the Vision tracker loses the
/// object, the lock goes to `SEARCHING` and, for a few seconds, compares feature prints of saved crops with
/// detector boxes and windows around the predicted position.
///
/// Rects are top-left origin normalized; Vision wants bottom-left, so every Vision call flips y.
final class TargetLock {
    /// Called off the main thread when the lock changes, and about 10 times a second while it moves.
    var onChange: ((TargetLockState?) -> Void)?
    /// Run the tracker on every Nth camera frame (2 under serious thermal pressure).
    var frameStride = 1
    var motion: LockMotionModel = CameraCompensatedMotion()

    static let searchTimeout = 5.0
    /// Feature print distances (smaller is more alike). Tuned by feel, adjust on device.
    static let detectorMatchDistance: Float = 0.55
    static let windowMatchDistance: Float = 0.40
    private static let budgetMs = 3.0
    private static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    private let lock = NSLock()
    private let trackQueue = DispatchQueue(label: "kestrel.lock.track", qos: .userInteractive)
    private let workQueue = DispatchQueue(label: "kestrel.lock.work", qos: .userInitiated)
    private var ciContext: CIContext { Imaging.context }

    private struct GalleryItem {
        let crop: CGImage
        let print: VNFeaturePrintObservation?
    }

    private struct ReacqJob {
        let id: Int
        let buffer: CVPixelBuffer
        let prediction: CGRect
        let elapsed: Double
        let prints: [VNFeaturePrintObservation]
        let detections: [CGRect]
    }

    // Guarded by `lock`.
    private var state: TargetLockState?
    private var pendingSeed: CGRect?
    private var lastObservation: VNDetectedObjectObservation?
    private var badFrames = 0
    private var history: [(t: Double, r: CGRect)] = []
    private var searchOrigin: LockKinematics?
    private var level: VNRequestTrackingLevel = .accurate
    private var levelFrames = 0
    private var avgMs = 0.0
    private var allowsFast = true
    private var frameCount = 0
    private var tracking = false
    private var latestBuffer: CVPixelBuffer?
    private var detBoxes: [CGRect] = []
    private var detTime = 0.0
    private var lastFuse = 0.0
    private var everLinked = false
    private var gallery: [GalleryItem] = []
    private var cropBusy = false
    private var lastCropAt = 0.0
    private var reacqBusy = false
    private var lastReacqAt = 0.0
    private var refRange: Double?
    private var refSize: Double = 0
    private var nextID = 0
    private var token = 0
    private var lastKey = ""
    private var lastPublish = 0.0

    // Track queue only.
    private var sequence = VNSequenceRequestHandler()
    private var sequenceLockID = -1

    // MARK: Public API

    /// False keeps the Vision tracker at `.accurate` even when it is slow (BALANCED and MAX, unless the phone is hot).
    func setAllowsFast(_ allowed: Bool) {
        lock.lock()
        allowsFast = allowed
        if !allowed, level == .fast {
            level = .accurate
            levelFrames = 0
            avgMs = 0
        }
        lock.unlock()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state != nil && state?.phase != .lost
    }

    func snapshot() -> TargetLockState? {
        lock.lock()
        defer { lock.unlock() }
        return makeSnapshot()
    }

    /// Lock onto a box (a tapped detection, a drawn rectangle or a watchlist vehicle).
    func start(rect: CGRect, track: Track?, origin: LockOrigin, watchLabel: String? = nil) {
        let r = Self.sanitize(rect)
        let now = CACurrentMediaTime()
        lock.lock()
        token += 1
        nextID += 1
        var s = TargetLockState(
            id: nextID, rect: r, rectTime: now, velocity: .zero, phase: .locked, confidence: 1,
            origin: origin, watchLabel: watchLabel, linkedTrackID: nil, linkedDisplayID: nil,
            category: nil, label: nil, startedAt: now, acquiredAt: now, searchingSince: nil
        )
        s.motionTime = now
        refRange = nil
        refSize = 0
        everLinked = false
        if let track {
            link(&s, track)
            everLinked = true
        }
        state = s
        pendingSeed = r
        lastObservation = VNDetectedObjectObservation(boundingBox: Self.flip(r))
        badFrames = 0
        history = [(now, r)]
        searchOrigin = nil
        gallery = []
        lastCropAt = 0
        lastFuse = track == nil ? 0 : now
        level = .accurate
        levelFrames = 0
        avgMs = 0
        lock.unlock()
        publish(force: true)
    }

    /// Lock onto whatever is under a point (normalized frame coordinates): a salient object, else a small fixed box.
    func start(atFramePoint p: CGPoint, origin: LockOrigin = .manual) {
        lock.lock()
        token += 1
        let mine = token
        let buffer = latestBuffer
        lock.unlock()
        guard let buffer else { return }

        workQueue.async { [self] in
            let rect = Self.salientRect(buffer, near: p) ?? Self.fixedBox(around: p, buffer: buffer)
            lock.lock()
            let current = token == mine
            lock.unlock()
            if current { start(rect: rect, track: nil, origin: origin) }
        }
    }

    func unlock() {
        lock.lock()
        token += 1
        state = nil
        pendingSeed = nil
        lastObservation = nil
        history = []
        gallery = []
        searchOrigin = nil
        lock.unlock()
        publish(force: true)
    }

    /// Camera frame queue, every frame. Cheap unless a lock is active.
    func process(_ buffer: CVPixelBuffer, time: Double, captureTime: Double = 0) {
        lock.lock()
        latestBuffer = buffer
        frameCount += 1
        guard state != nil, state?.phase != .lost, !tracking, frameCount % max(1, frameStride) == 0 else {
            lock.unlock()
            return
        }
        tracking = true
        lock.unlock()

        trackQueue.async { [self] in
            trackFrame(buffer, time, pts: captureTime > 0 ? captureTime : time)
            lock.lock()
            tracking = false
            lock.unlock()
        }
    }

    /// Analysis queue, once per detector pass, after the multi-object tracker ran. `tracks` are confirmed tracks.
    func fuse(tracks: [Track], detections: [Detection], time: Double) {
        var changed = false
        lock.lock()
        detBoxes = detections.map { $0.rect }
        detTime = time
        if var s = state, s.phase != .lost {
            changed = fuseLocked(&s, tracks: tracks, time: time)
            if state != nil { state = s }
        }
        lock.unlock()
        if changed { publish(force: true) }
    }

    // MARK: Fusion (lock held)

    private func fuseLocked(_ s: inout TargetLockState, tracks: [Track], time: Double) -> Bool {
        var changed = false
        var match: Track?

        if let id = s.linkedTrackID {
            match = tracks.first { $0.id == id }
            if match == nil {
                s.linkedTrackID = nil
                s.linkedDisplayID = nil
                changed = true
            }
        }
        if match == nil, s.phase == .locked {
            let reference = rect(at: time) ?? s.rect
            var best: (track: Track, iou: CGFloat)?
            for t in tracks where t.misses == 0 {
                let v = Tracker.iou(reference, t.rect)
                if v >= 0.45, v > (best?.iou ?? 0) { best = (t, v) }
            }
            if let best {
                match = best.track
                link(&s, best.track)
                everLinked = true
                changed = true
            }
        }
        guard let m = match, m.misses == 0 else { return changed }

        if s.phase == .searching {
            // The multi-object tracker found the same track again: trust its id.
            let mid = CGPoint(x: m.rect.midX, y: m.rect.midY)
            let at = CGPoint(x: s.rect.midX, y: s.rect.midY)
            if hypot(mid.x - at.x, mid.y - at.y) < 0.5 {
                state = s
                reacquireLocked(m.rect, time: CACurrentMediaTime())
                if let updated = state { s = updated }
                return true
            }
            return changed
        }

        if let range = m.rangeM {
            refRange = range
            refSize = Self.size(of: s.rect)
        }
        s.closingMps = m.closingMps
        s.label = m.label
        lastFuse = time

        // The detector box is a little old: move it by how far the lock moved since then.
        var det = m.rect
        if let past = rect(at: time), past.width > 0, past.height > 0 {
            let sx = s.rect.width / past.width
            let sy = s.rect.height / past.height
            let w = det.width * min(max(sx, 0.5), 2)
            let h = det.height * min(max(sy, 0.5), 2)
            let cx = det.midX + (s.rect.midX - past.midX)
            let cy = det.midY + (s.rect.midY - past.midY)
            det = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
        }
        if Tracker.iou(det, s.rect) < 0.88 {
            pendingSeed = Self.sanitize(det)
        }
        return changed
    }

    private func link(_ s: inout TargetLockState, _ t: Track) {
        s.linkedTrackID = t.id
        s.linkedDisplayID = t.displayID
        s.category = t.category
        s.label = t.label
        if let range = t.rangeM {
            refRange = range
            refSize = Self.size(of: s.rect)
        }
    }

    /// Lock held. Puts the lock back to `LOCKED` on `rect` and restarts the Vision tracker from it.
    private func reacquireLocked(_ rect: CGRect, time: Double) {
        guard var s = state else { return }
        let r = Self.sanitize(rect)
        s.phase = .locked
        s.rect = r
        s.rectTime = time
        s.motionTime = time
        s.ownVelocity = .zero
        s.acquiredAt = time
        s.searchingSince = nil
        s.confidence = 0.6
        state = s
        pendingSeed = r
        lastObservation = VNDetectedObjectObservation(boundingBox: Self.flip(r))
        badFrames = 0
        history = [(time, r)]
        searchOrigin = nil
    }

    private func rect(at t: Double) -> CGRect? {
        history.min { abs($0.t - t) < abs($1.t - t) }?.r
    }

    // MARK: Per-frame tracking (track queue)

    private func trackFrame(_ buffer: CVPixelBuffer, _ time: Double, pts: Double) {
        lock.lock()
        guard let s = state, s.phase != .lost else {
            lock.unlock()
            return
        }
        let id = s.id
        let phase = s.phase
        let seed = pendingSeed
        pendingSeed = nil
        var observation = lastObservation
        let wanted = level
        lock.unlock()

        if phase == .searching {
            searchFrame(buffer, time, id: id)
            return
        }

        if sequenceLockID != id {
            sequence = VNSequenceRequestHandler()
            sequenceLockID = id
        }
        if let seed { observation = VNDetectedObjectObservation(boundingBox: Self.flip(seed)) }
        guard let input = observation else { return }

        let request = VNTrackObjectRequest(detectedObjectObservation: input)
        request.trackingLevel = wanted
        let token = PerfStats.shared.begin(.lock)
        var failed = false
        do {
            try sequence.perform([request], on: buffer, orientation: .up)
        } catch {
            failed = true
        }
        let ms = PerfStats.shared.end(token)
        let result: VNDetectedObjectObservation? = failed ? nil : (request.results?.first as? VNDetectedObjectObservation)

        var cropJob: CGRect?
        lock.lock()
        guard state?.id == id, state?.phase == .locked else {
            lock.unlock()
            return
        }
        let previous = state!.rect

        var newRect: CGRect?
        var conf: Float = 0
        if let r = result {
            newRect = Self.unflip(r.boundingBox)
            conf = r.confidence
        }
        var good = false
        var exited = false
        if let n = newRect {
            let area = n.width * n.height
            let visible = n.intersection(Self.unit)
            let seen = visible.isNull ? 0 : visible.width * visible.height / max(area, 1e-9)
            exited = seen < 0.3
            let ratio = area / max(previous.width * previous.height, 1e-6)
            good = conf >= 0.3 && n.width >= 0.008 && n.height >= 0.008 && ratio > 0.25 && ratio < 4 && !exited
        }

        if good, let n = newRect {
            badFrames = 0
            lastObservation = result
            let dt = time - state!.rectTime
            var v = state!.velocity
            if dt > 0.002, dt < 0.1 {
                let raw = CGVector(dx: (n.midX - previous.midX) / CGFloat(dt), dy: (n.midY - previous.midY) / CGFloat(dt))
                v = CGVector(dx: v.dx * 0.75 + raw.dx * 0.25, dy: v.dy * 0.75 + raw.dy * 0.25)
            }
            // Own motion: what is left of the movement once the camera's part (gyro + registration) is removed.
            let lastMotion = state!.motionTime
            var own = state!.ownVelocity
            let span = pts - lastMotion
            if lastMotion > 0, span > 0.002, span < 0.1 {
                let expected = EgoMotion.shared.warp(previous, from: lastMotion, elapsed: span)
                if expected.midX.isFinite, expected.midY.isFinite {
                    let rawX = (n.midX - expected.midX) / CGFloat(span)
                    let rawY = (n.midY - expected.midY) / CGFloat(span)
                    own = CGVector(dx: own.dx * 0.75 + min(max(rawX, -1.5), 1.5) * 0.25,
                                   dy: own.dy * 0.75 + min(max(rawY, -1.5), 1.5) * 0.25)
                }
            } else if lastMotion <= 0 {
                own = .zero
            }
            state!.rect = n
            state!.rectTime = time
            state!.motionTime = pts
            state!.ownVelocity = own
            state!.velocity = v
            state!.confidence = state!.confidence * 0.7 + conf * 0.3
            history.append((time, n))
            history.removeAll { time - $0.t > 0.5 }
            cropJob = cropDue(buffer, rect: n, time: time)
        } else {
            badFrames += 1
            state!.confidence = state!.confidence * 0.7 + conf * 0.3
            if let r = result, !exited, newRect != nil { lastObservation = r }
            if exited || badFrames >= 5 {
                searchOrigin = LockKinematics(rect: previous, time: state!.rectTime, velocity: state!.velocity)
                state!.phase = .searching
                state!.searchingSince = time
                lastReacqAt = 0
                lastObservation = nil
                history = []
            }
        }

        updateBudget(ms)
        state!.trackMs = avgMs
        state!.accurate = level == .accurate
        let phaseChanged = state!.phase != .locked
        lock.unlock()

        if let cropJob { scheduleCrop(buffer, rect: cropJob, id: id) }
        publish(force: phaseChanged)
    }

    /// Lock held. Switches to the fast tracker when a frame costs too much, and retries accurate after a while.
    private func updateBudget(_ ms: Double) {
        avgMs = avgMs == 0 ? ms : avgMs * 0.9 + ms * 0.1
        levelFrames += 1
        if level == .accurate, allowsFast, levelFrames > 30, avgMs > Self.budgetMs {
            level = .fast
            levelFrames = 0
            avgMs = 0
        } else if level == .fast, levelFrames > 600 {
            level = .accurate
            levelFrames = 0
            avgMs = 0
        }
    }

    // MARK: Searching

    private func searchFrame(_ buffer: CVPixelBuffer, _ time: Double, id: Int) {
        var job: ReacqJob?
        var timedOut = false

        lock.lock()
        guard state?.id == id, state?.phase == .searching, let origin = searchOrigin, let since = state?.searchingSince else {
            lock.unlock()
            return
        }
        let predicted = motion.predict(origin, at: time)
        state!.rect = predicted.rect
        state!.rectTime = time
        state!.motionTime = time
        state!.ownVelocity = predicted.velocity
        state!.velocity = predicted.velocity
        let elapsed = time - since

        if elapsed > Self.searchTimeout {
            state!.phase = .lost
            state!.velocity = .zero
            timedOut = true
        } else if !reacqBusy, time - lastReacqAt >= 0.2 {
            let prints = gallery.compactMap { $0.print }
            if !prints.isEmpty {
                reacqBusy = true
                lastReacqAt = time
                let boxes = CACurrentMediaTime() - detTime < 0.5 ? detBoxes : []
                job = ReacqJob(id: id, buffer: buffer, prediction: predicted.rect, elapsed: elapsed, prints: prints, detections: boxes)
            }
        }
        lock.unlock()

        publish(force: timedOut)
        if let job {
            workQueue.async { [self] in reacquire(job) }
        }
    }

    private func reacquire(_ job: ReacqJob) {
        defer {
            lock.lock()
            reacqBusy = false
            lock.unlock()
        }

        let predicted = job.prediction
        let centre = CGPoint(x: predicted.midX, y: predicted.midY)
        let radius = min(0.6, 0.18 + 0.12 * job.elapsed)
        let refArea = max(predicted.width * predicted.height, 1e-6)

        var boxes: [(rect: CGRect, fromDetector: Bool)] = []
        for d in job.detections {
            let ratio = d.width * d.height / refArea
            guard ratio > 0.25, ratio < 4, hypot(d.midX - centre.x, d.midY - centre.y) <= radius else { continue }
            boxes.append((d, true))
        }
        for (dx, dy) in [(0.0, 0.0), (-0.7, 0.0), (0.7, 0.0), (0.0, -0.7), (0.0, 0.7)] {
            let w = predicted.width
            let h = predicted.height
            let r = CGRect(x: centre.x + CGFloat(dx) * w - w / 2, y: centre.y + CGFloat(dy) * h - h / 2, width: w, height: h)
            let inside = r.intersection(Self.unit)
            guard !inside.isNull, inside.width * inside.height >= 0.6 * w * h else { continue }
            boxes.append((r, false))
        }
        boxes.sort {
            hypot($0.rect.midX - centre.x, $0.rect.midY - centre.y) < hypot($1.rect.midX - centre.x, $1.rect.midY - centre.y)
        }

        var scored: [(rect: CGRect, distance: Float, fromDetector: Bool)] = []
        for box in boxes.prefix(8) {
            let rect = Self.sanitize(box.rect)
            guard let crop = makeCrop(job.buffer, rect: rect, maxDimension: 160),
                  let print = Self.featurePrint(crop) else { continue }
            var best: Float?
            for reference in job.prints {
                if let d = Self.distance(print, reference), d < (best ?? .greatestFiniteMagnitude) { best = d }
            }
            if let best { scored.append((rect, best, box.fromDetector)) }
        }
        scored.sort { $0.distance < $1.distance }
        guard let top = scored.first else { return }
        let limit = top.fromDetector ? Self.detectorMatchDistance : Self.windowMatchDistance
        guard top.distance < limit else { return }
        // Two near identical candidates (a row of the same parked car) is not a match.
        if scored.count > 1, scored[1].distance < top.distance * 1.1, Tracker.iou(scored[1].rect, top.rect) < 0.3 { return }

        lock.lock()
        let stillSearching = state?.id == job.id && state?.phase == .searching
        if stillSearching { reacquireLocked(top.rect, time: CACurrentMediaTime()) }
        lock.unlock()
        if stillSearching { publish(force: true) }
    }

    // MARK: Reference crops

    /// Lock held. Returns the rect to crop when it is time to take another reference crop.
    private func cropDue(_ buffer: CVPixelBuffer, rect: CGRect, time: Double) -> CGRect? {
        guard !cropBusy, time - lastCropAt >= 1.0, let s = state else { return nil }
        let verified = time - lastFuse < 0.6
        guard verified || !everLinked || time - s.startedAt < 2 else { return nil }
        let edge: CGFloat = 0.01
        guard rect.minX > edge, rect.minY > edge, rect.maxX < 1 - edge, rect.maxY < 1 - edge else { return nil }
        let w = CGFloat(CVPixelBufferGetWidth(buffer))
        let h = CGFloat(CVPixelBufferGetHeight(buffer))
        guard rect.width * w >= 24, rect.height * h >= 24 else { return nil }
        cropBusy = true
        lastCropAt = time
        return rect
    }

    private func scheduleCrop(_ buffer: CVPixelBuffer, rect: CGRect, id: Int) {
        workQueue.async { [self] in
            let crop = makeCrop(buffer, rect: rect, maxDimension: 384)
            let print = crop.flatMap { Self.featurePrint($0) }
            lock.lock()
            cropBusy = false
            var changed = false
            if let crop, state?.id == id {
                gallery.append(GalleryItem(crop: crop, print: print))
                if gallery.count > 5 { gallery.removeFirst() }
                state!.referenceCrop = crop
                state!.cropVersion += 1
                changed = true
            }
            lock.unlock()
            if changed { publish(force: true) }
        }
    }

    private func makeCrop(_ buffer: CVPixelBuffer, rect: CGRect, maxDimension: CGFloat) -> CGImage? {
        let W = CGFloat(CVPixelBufferGetWidth(buffer))
        let H = CGFloat(CVPixelBufferGetHeight(buffer))
        let padded = rect.insetBy(dx: -rect.width * 0.04, dy: -rect.height * 0.04).intersection(Self.unit)
        guard !padded.isNull else { return nil }
        // Core Image uses a bottom-left origin.
        let crop = CGRect(x: padded.minX * W, y: (1 - padded.maxY) * H, width: padded.width * W, height: padded.height * H).integral
        guard crop.width >= 8, crop.height >= 8 else { return nil }
        var image = CIImage(cvPixelBuffer: buffer)
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let scale = min(1, maxDimension / max(crop.width, crop.height))
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let out = CGRect(x: 0, y: 0, width: max(1, floor(crop.width * scale)), height: max(1, floor(crop.height * scale)))
        return ciContext.createCGImage(image, from: out)
    }

    private static func featurePrint(_ image: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFill
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        return request.results?.first as? VNFeaturePrintObservation
    }

    private static func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float? {
        var d: Float = 0
        do { try a.computeDistance(&d, to: b) } catch { return nil }
        return d
    }

    // MARK: Seeding helpers

    /// The salient object under (or nearest to) a point, as a normalized top-left rect.
    private static func salientRect(_ buffer: CVPixelBuffer, near p: CGPoint) -> CGRect? {
        let request = VNGenerateObjectnessBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
        do { try handler.perform([request]) } catch { return nil }
        guard let observation = request.results?.first as? VNSaliencyImageObservation,
              let objects = observation.salientObjects else { return nil }

        let rects = objects.map { unflip($0.boundingBox) }.filter {
            $0.width >= 0.01 && $0.height >= 0.01 && $0.width * $0.height <= 0.45
        }
        let containing = rects.filter { $0.insetBy(dx: -0.015, dy: -0.015).contains(p) }
        if let r = containing.min(by: { $0.width * $0.height < $1.width * $1.height }) { return r }

        let near = rects
            .map { (rect: $0, distance: hypot($0.midX - p.x, $0.midY - p.y)) }
            .filter { $0.distance < 0.15 }
            .min { $0.distance < $1.distance }
        return near?.rect
    }

    /// A square of 15% of the short side centred on the point.
    private static func fixedBox(around p: CGPoint, buffer: CVPixelBuffer) -> CGRect {
        let W = CGFloat(CVPixelBufferGetWidth(buffer))
        let H = CGFloat(CVPixelBufferGetHeight(buffer))
        let side = 0.15 * min(W, H)
        let w = side / W
        let h = side / H
        let x = min(max(p.x - w / 2, 0), 1 - w)
        let y = min(max(p.y - h / 2, 0), 1 - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: Geometry

    static func flip(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    static func unflip(_ r: CGRect) -> CGRect { flip(r) }

    /// Inside the frame and not smaller than about 1% of it.
    static func sanitize(_ rect: CGRect) -> CGRect {
        var r = rect.intersection(unit)
        if r.isNull || r.isEmpty { r = CGRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1) }
        let w = max(r.width, 0.012)
        let h = max(r.height, 0.012)
        let x = min(max(r.midX - w / 2, 0), 1 - w)
        let y = min(max(r.midY - h / 2, 0), 1 - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func size(of r: CGRect) -> Double {
        Double(max(r.width * r.height, 1e-9)).squareRoot()
    }

    // MARK: Publishing

    /// Lock held.
    private func makeSnapshot() -> TargetLockState? {
        guard var s = state else { return nil }
        if s.phase == .locked, let range = refRange, refSize > 0 {
            let now = Self.size(of: s.rect)
            let scaled = range * refSize / now
            s.rangeM = scaled >= 1 && scaled <= 400 ? scaled : nil
        }
        return s
    }

    private func publish(force: Bool) {
        lock.lock()
        guard let handler = onChange else {
            lock.unlock()
            return
        }
        let snap = makeSnapshot()
        let now = CACurrentMediaTime()
        let key = snap.map { "\($0.id)|\($0.phase.rawValue)|\($0.linkedTrackID ?? -1)|\($0.cropVersion)|\($0.label ?? "")" } ?? "nil"
        if !force, key == lastKey, now - lastPublish < 0.1 {
            lock.unlock()
            return
        }
        lastKey = key
        lastPublish = now
        lock.unlock()
        handler(snap)
    }
}
