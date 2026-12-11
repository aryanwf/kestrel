import Foundation
import CoreGraphics
import QuartzCore
import Network
import Vision

// MARK: - Published value types

struct VehicleIntel: Equatable {
    enum State { case pending, partial, resolved, unresolved }

    var state: State = .pending
    var stage: VehicleStage = .pending
    var make = ""
    var model = ""
    var trim = ""
    /// Generation code such as `XV70`, may be empty.
    var generation = ""
    /// Production years of the generation, for example `2018-24`.
    var years = ""
    /// Confidence in the generation / years alone.
    var generationConfidence: Double = 0
    var body = ""
    var color = ""
    /// Calibrated confidence in make and model.
    var confidence: Double = 0
    /// At least two independent sources agree with confidence 0.85 or more.
    var confirmed = false
    /// Badge word read on the vehicle, if any.
    var badge: String?
    var spec: VehicleSpec?
    /// Runner-up answers with confidences, best first (at most 3).
    var alternatives: [VehicleAlternative] = []
    /// Independent source groups behind the answer.
    var agreeing = 0
    /// Progressive HUD text: `ID PENDING`, `TOYOTA ?`, `TOYOTA CAMRY`, `TOYOTA CAMRY // XV70 // 2018-24`,
    /// `... // CONFIRMED`, or `UNRESOLVED`.
    var display = "ID PENDING"
    /// One short line for the box label: `TOYOTA CAMRY // 2018-24`.
    var boxLine = "ID PENDING"
    /// Extra lines for the locked target and the panel: `GEN C6 // 2005-13`, `6.2L V8 // 430HP // RWD`, `ALT: HONDA ACCORD 0.34`.
    var detailLines: [String] = []

    init() {}

    init(fused: FusedVehicleID, badge: String?) {
        self.badge = badge
        stage = fused.stage
        make = fused.make
        model = fused.model
        trim = fused.trim
        generation = fused.generation
        years = fused.years
        generationConfidence = fused.generationConfidence
        body = fused.body
        color = fused.color
        confidence = fused.confidence
        confirmed = fused.confirmed
        spec = fused.spec
        alternatives = fused.alternatives
        agreeing = fused.agreeing
        display = fused.display
        boxLine = fused.boxLine
        switch fused.stage {
        case .pending: state = .pending
        case .unresolved: state = .unresolved
        case .makeOnly: state = .partial
        case .model, .generation, .confirmed: state = .resolved
        }

        var lines: [String] = []
        if fused.stage.rawValue >= VehicleStage.generation.rawValue {
            if !generation.isEmpty {
                lines.append("GEN " + generation + (years.isEmpty ? "" : " // " + years))
            } else if !years.isEmpty {
                lines.append("YEARS " + years)
            }
        }
        if fused.stage.rawValue >= VehicleStage.model.rawValue, !trim.isEmpty { lines.append("TRIM " + trim) }
        if let spec, !spec.isEmpty { lines.append(spec.line) }
        if !fused.confirmed, let alt = fused.alternatives.first, alt.confidence >= 0.12 {
            lines.append("ALT: " + alt.label + String(format: " %.2f", alt.confidence))
        }
        detailLines = lines
    }
}

struct IntelTarget: Equatable {
    let trackID: String
    /// Watchlist label or `MANUAL LOCK`.
    let label: String
    let description: String
    let manual: Bool
}

struct SceneCallout: Identifiable, Equatable {
    let id = UUID()
    /// For example `Deciduous tree`.
    let label: String
    let facts: [String]
    /// Normalized rect, top-left origin, relative to the upright camera frame.
    let rect: CGRect
    let created: CFTimeInterval
    let expires: CFTimeInterval
    /// Gemini's own confidence, 0...1 (0 when it gave none).
    var confidence: Double = 0
}

/// What the target lock reports about a non-vehicle (or unidentified) target, from one Gemini call.
struct TargetIdent: Equatable {
    var label: String
    var detail: String
    var confidence: Double
}

/// Implemented by the app model so `IntelService` can create and drop target locks (main thread).
protocol TargetLockDriving: AnyObject {
    var hasActiveLock: Bool { get }
    /// Locks the live track with this `Track.displayID`. Returns false if the track is gone.
    @discardableResult func lockTrack(displayID: String, watchLabel: String?) -> Bool
    func unlockTarget()
}

// MARK: - Gemini response shapes

private struct TargetGuess: Decodable {
    let label: String?
    let detail: String?
    let confidence: Double?
}

private struct SceneItem: Decodable {
    let label: String?
    let facts: [String]?
    let box: [Double]?
    let confidence: Double?

    enum CodingKeys: String, CodingKey {
        case label, facts, confidence
        case box = "box_2d"
    }
}

// MARK: - Service

/// Cloud + on-device vehicle intel. Call every method on the main thread; all network and OCR work
/// runs off the main thread and results are applied back on main.
final class IntelService: ObservableObject {
    @Published var vehicles: [String: VehicleIntel] = [:]
    @Published private(set) var target: IntelTarget?
    @Published private(set) var callouts: [SceneCallout] = []
    /// Plain-words problem with the cloud connection (`No Gemini API key`, `OpenRouter limit reached`); nil when all is well.
    @Published private(set) var intelIssue: String? = "No Gemini API key"
    /// `FREE 212/500` on the free tier, empty on the paid tier.
    @Published private(set) var quotaBadge = ""
    /// Share of today's requests left (1 when unknown).
    @Published private(set) var quotaFraction = 1.0
    @Published private(set) var lockedTrackID: String?
    /// Gemini's answer for the locked object, by lock id (`TargetLockState.id`).
    @Published private(set) var targetIdents: [Int: TargetIdent] = [:]
    weak var lockDriver: TargetLockDriving?
    /// Host vehicle mode: evidence about the car the phone is in.
    @Published private(set) var host = HostVehicleState()

    static let calloutLifetime: CFTimeInterval = 5
    private static var sceneInterval: CFTimeInterval { QuotaManager.shared.isFree ? 18 : 5 }
    private static let minRequestGap: CFTimeInterval = 0.34
    private static let maxInFlight = 2
    private static let maxAttempts = 3

    /// One cloud request waiting for its turn. The queue is ordered by `kind`; stale jobs are dropped unsent.
    struct Job {
        let kind: IntelKind
        let routes: [VisionRoute]
        var attempts = 0
        let expires: CFTimeInterval
        let isStale: () -> Bool
        /// Called instead of sending when the job is dropped unsent (stale, expired, quota used up).
        let onStale: () -> Void
        let work: (VisionRoute) async throws -> Void
        /// Called when the job failed for good.
        let onFail: () -> Void

        init(kind: IntelKind, routes: [VisionRoute], ttl: CFTimeInterval = 25, isStale: @escaping () -> Bool = { false },
             onStale: @escaping () -> Void = {}, work: @escaping (VisionRoute) async throws -> Void, onFail: @escaping () -> Void) {
            self.kind = kind
            self.routes = routes
            self.expires = CACurrentMediaTime() + ttl
            self.isStale = isStale
            self.onStale = onStale
            self.work = work
            self.onFail = onFail
        }
    }

    let quota = QuotaManager.shared
    private var queue: [Job] = []
    private var inFlight = 0
    private var lastStart: CFTimeInterval = 0
    /// No request before this time (connection lost).
    var netBlockedUntil: CFTimeInterval = 0
    private var pumpScheduled = false
    private var lastErrors: [VisionProviderID: String] = [:]
    var online = true

    /// Per-vehicle evidence, queries and fusion state (see `IntelService+Vehicles.swift`). Main thread only.
    var dossiers: [String: VehicleDossier] = [:]
    var watchHits: [String: IntelTarget] = [:]
    var lastWatchHit: String?
    private var identifiedLocks: Set<Int> = []

    private var sceneBusy = false
    private var sceneQueued = false
    private var sceneGrabID = 0
    private var lastSceneAt: CFTimeInterval = 0

    private var evidence = HostEvidence()
    private var hostActive = false
    private var hostBusy = false
    private var hostQueued = false
    private var hostGrabID = 0
    private var lastHostAt: CFTimeInterval = 0
    private var hostStart: CFTimeInterval = 0
    private static var hostInterval: CFTimeInterval { QuotaManager.shared.isFree ? 12 : 4 }
    private static var hostConfirmedInterval: CFTimeInterval { QuotaManager.shared.isFree ? 60 : 20 }

    private let monitor = NWPathMonitor()
    private var timer: Timer?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.online = path.status == .satisfied
                self?.refreshStatus()
            }
        }
        monitor.start(queue: DispatchQueue(label: "kestrel.intel.net"))
        DispatchQueue.main.async { [weak self] in
            self?.refreshStatus()
            self?.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.tick()
            }
        }
    }

    deinit {
        monitor.cancel()
        timer?.invalidate()
    }

    // MARK: Public API

    /// Lock the HUD target to a track (user tapped it).
    func lock(trackID: String) {
        lockedTrackID = trackID
        refreshTarget()
        lockDriver?.lockTrack(displayID: trackID, watchLabel: nil)
    }

    func unlock() {
        let had = lockedTrackID != nil
        lockedTrackID = nil
        refreshTarget()
        if had { lockDriver?.unlockTarget() }
    }

    /// Identify the locked object (street furniture, signs, buildings, anything that is not a known vehicle) with one
    /// Gemini call per lock. Skipped for people. Returns true when a request was queued.
    @discardableResult
    func identifyTarget(lockID: Int, crop: CGImage) -> Bool {
        guard Settings.intelEnabled, online, !identifiedLocks.contains(lockID) else { return false }
        let routes = usableRoutes(kind: .locked)
        guard !routes.isEmpty else { return false }
        identifiedLocks.insert(lockID)

        let media = Self.res(GeminiClient.mediumRes)
        enqueue(Job(kind: .locked, routes: routes, ttl: 40, work: { [weak self] route in
            let guess = try await IntelService.queryTarget(route: route, crop: crop, media: media)
            await MainActor.run { self?.applyTargetGuess(lockID: lockID, guess: guess) }
        }, onFail: { [weak self] in
            self?.identifiedLocks.remove(lockID)
        }))
        return true
    }

    private func applyTargetGuess(lockID: Int, guess: TargetGuess) {
        let label = IntelService.clean(guess.label).uppercased()
        guard !label.isEmpty else { return }
        targetIdents[lockID] = TargetIdent(
            label: label,
            detail: IntelService.clean(guess.detail).uppercased(),
            confidence: min(max(guess.confidence ?? 0, 0), 1)
        )
        if targetIdents.count > 8, let oldest = targetIdents.keys.min() { targetIdents[oldest] = nil }
    }

    /// Tap on a track: locks it, or unlocks if it is already locked.
    func toggleLock(trackID: String) {
        if lockedTrackID == trackID { unlock() } else { lock(trackID: trackID) }
    }

    /// Call when a track is gone for good. Drops its watchlist hit and manual lock.
    func trackEnded(_ trackID: String) {
        finishVehicle(trackID)
        watchHits[trackID] = nil
        if lockedTrackID == trackID { lockedTrackID = nil }
        refreshTarget()
    }

    /// Cheap to call every frame. Only when scene callouts are due does it call `requestFrame`, once.
    /// The requester must call `deliver` (from any thread) with a camera image (at most 768 px), or with nil to skip this attempt; it must not keep the camera
    /// buffer. Skipped attempts are retried after about 0.5 s.
    func sceneTick(requestFrame: (_ deliver: @escaping (CGImage?) -> Void) -> Void) {
        guard Settings.intelEnabled, Settings.sceneCalloutsEnabled, !sceneBusy, online else { return }
        let now = CACurrentMediaTime()
        guard now - lastSceneAt >= Self.sceneInterval, !usableRoutes(kind: .scene, now: now).isEmpty,
              now >= netBlockedUntil else { return }

        lastSceneAt = now
        sceneBusy = true
        sceneGrabID += 1
        let grabID = sceneGrabID
        requestFrame { [weak self] image in
            DispatchQueue.main.async { self?.sceneFrameArrived(image, grabID: grabID) }
        }
    }

    /// Host vehicle mode. Same contract as `sceneTick` (same frame format). Sends a frame about every
    /// 4 s until the car is confirmed, then every 20 s to keep it confirmed. Shares the request queue and
    /// back-off with everything else.
    func hostTick(requestFrame: (_ deliver: @escaping (CGImage?) -> Void) -> Void) {
        guard Settings.hostVehicleMode else {
            if hostActive { resetHost() }
            return
        }
        hostActive = true
        guard Settings.intelEnabled, !hostBusy else { return }
        // The on-device model is used when the cloud is not an option or is running low.
        let now = CACurrentMediaTime()
        let cloudOK = online && !usableRoutes(kind: .host, now: now).isEmpty && now >= netBlockedUntil
        let local = !cloudOK && OnDeviceVehicleID.isAvailable
        guard local || cloudOK else { return }
        let interval = host.confirmed ? Self.hostConfirmedInterval : Self.hostInterval
        guard now - lastHostAt >= interval else { return }

        if hostStart == 0 { hostStart = now }
        lastHostAt = now
        hostBusy = true
        hostGrabID += 1
        let grabID = hostGrabID
        requestFrame { [weak self] image in
            DispatchQueue.main.async { self?.hostFrameArrived(image, grabID: grabID, local: local) }
        }
    }

    private func resetHost() {
        hostActive = false
        hostBusy = false
        hostQueued = false
        hostStart = 0
        lastHostAt = 0
        evidence = HostEvidence()
        host = HostVehicleState()
    }

    private func hostFrameArrived(_ image: CGImage?, grabID: Int, local: Bool) {
        guard grabID == hostGrabID, hostBusy, !hostQueued else { return }
        guard let image else {
            hostBusy = false
            lastHostAt = CACurrentMediaTime() - Self.hostInterval + 0.5
            return
        }
        hostQueued = true
        if local {
            Task { [weak self] in
                let guess = try? await OnDeviceVehicleID.identify(image)
                await MainActor.run {
                    if let guess {
                        self?.applyHost(guess, onDevice: true)
                    } else {
                        self?.hostBusy = false
                        self?.hostQueued = false
                    }
                }
            }
            return
        }
        let routes = usableRoutes(kind: .host)
        let media = Self.res(GeminiClient.mediumRes)
        let reset: () -> Void = { [weak self] in
            self?.hostBusy = false
            self?.hostQueued = false
        }
        guard !routes.isEmpty else {
            reset()
            return
        }
        enqueue(Job(kind: .host, routes: routes, ttl: 12, isStale: { !Settings.hostVehicleMode || !Settings.intelEnabled }, onStale: reset, work: { [weak self] route in
            let guess = try await IntelService.queryHost(route: route, frame: image, media: media)
            await MainActor.run { self?.applyHost(guess) }
        }, onFail: reset))
    }

    private func applyHost(_ guess: HostGuess, onDevice: Bool = false) {
        hostBusy = false
        hostQueued = false
        guard hostActive else { return }
        var next = evidence.add(guess, elapsed: max(0, CACurrentMediaTime() - hostStart))
        next.onDevice = onDevice
        host = next
    }

    private func sceneFrameArrived(_ image: CGImage?, grabID: Int) {
        guard grabID == sceneGrabID, sceneBusy, !sceneQueued else { return }
        guard let image else {
            sceneBusy = false
            lastSceneAt = CACurrentMediaTime() - Self.sceneInterval + 0.5
            return
        }
        sceneQueued = true
        let routes = usableRoutes(kind: .scene)
        let media = Self.res(GeminiClient.lowRes)
        let reset: () -> Void = { [weak self] in
            self?.sceneBusy = false
            self?.sceneQueued = false
        }
        guard !routes.isEmpty else {
            reset()
            return
        }
        enqueue(Job(kind: .scene, routes: routes, ttl: 10, isStale: { !Settings.sceneCalloutsEnabled || !Settings.intelEnabled }, onStale: reset, work: { [weak self] route in
            let items = try await IntelService.queryScene(route: route, frame: image, media: media)
            await MainActor.run { self?.applyScene(items) }
        }, onFail: reset))
    }

    // MARK: Applying results (main thread)

    private func applyScene(_ items: [SceneItem]) {
        sceneBusy = false
        sceneQueued = false
        let now = CACurrentMediaTime()
        var result: [SceneCallout] = []
        for item in items.prefix(4) {
            guard let label = item.label, !label.isEmpty, let box = item.box, box.count == 4 else { continue }
            let ymin = min(max(box[0], 0), 1000) / 1000
            let xmin = min(max(box[1], 0), 1000) / 1000
            let ymax = min(max(box[2], 0), 1000) / 1000
            let xmax = min(max(box[3], 0), 1000) / 1000
            guard xmax > xmin, ymax > ymin else { continue }
            result.append(SceneCallout(
                label: DisplayText.plain(label),
                facts: Array((item.facts ?? []).prefix(2)).map { DisplayText.sentence($0) },
                rect: CGRect(x: xmin, y: ymin, width: xmax - xmin, height: ymax - ymin),
                created: now,
                expires: now + Self.calloutLifetime,
                confidence: min(max(item.confidence ?? 0, 0), 1)
            ))
        }
        callouts = result
    }

    func refreshTarget() {
        let next: IntelTarget?
        if let locked = lockedTrackID {
            next = IntelTarget(trackID: locked, label: "MANUAL LOCK", description: vehicles[locked]?.display ?? "ID PENDING", manual: true)
        } else if let id = lastWatchHit, let hit = watchHits[id] {
            next = hit
        } else {
            next = watchHits.values.first
        }
        if next != target { target = next }
    }

    static func clean(_ text: String?) -> String {
        let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "unknown", "n/a", "none", "null", "unsure", "?": return ""
        default: return value
        }
    }

    // MARK: Requests (off main)

    private static func queryTarget(route: VisionRoute, crop: CGImage, media: String?) async throws -> TargetGuess {
        guard let jpeg = GeminiClient.jpeg(from: crop, maxDimension: 384, quality: 0.7) else { throw VisionError.decoding }

        let prompt = """
        Identify the single main object in this image, which a camera app has locked onto. It may be street furniture, a sign, a pole, a building part, a tree, a vehicle, an animal or anything else.
        label is a short name in 1 to 3 words, for example "street lamp", "bus shelter", "stop sign", "parked van".
        detail is at most 3 words about type or material, for example "cast iron", "red brick", "white, high roof".
        Never read licence plates or identify people. If the image is too small, blurry or unclear, leave label empty and use confidence 0. confidence is between 0 and 1.
        """
        let schema = Schema.object([
            ("label", Schema.string()),
            ("detail", Schema.string()),
            ("confidence", Schema.number("0 to 1")),
        ])
        let request = VisionRequest(prompt: prompt, jpegs: [jpeg], schema: schema, maxOutputTokens: 200, mediaResolution: media)
        return try await route.send(request).decode(TargetGuess.self)
    }

    private static func queryHost(route: VisionRoute, frame: CGImage, media: String?) async throws -> HostGuess {
        guard let jpeg = GeminiClient.jpeg(from: frame, maxDimension: 768, quality: 0.7) else { throw VisionError.decoding }

        let prompt = """
        This frame comes from a phone mounted INSIDE a car, looking forward through the windshield. Identify the car the phone is sitting in, using only interior and cabin clues: dashboard shape, steering wheel and its logo, gauge cluster, infotainment screen, air vents, gear shifter, door panel, seats, and any part of the hood or A-pillars you can see.
        Ignore every other vehicle seen outside.
        Give make, model and generation (production years such as "2015-23"). clues are up to 4 short observations visible in this frame, each like "PART // DETAIL" in capitals, at most 28 characters, for example "STEERING WHEEL // DODGE BADGE".
        confidence is between 0 and 1. If the interior is not visible or you cannot tell, leave make and model empty, give no clues you cannot see, and use confidence 0. Do not guess.
        """
        let schema = Schema.object([
            ("make", Schema.string()),
            ("model", Schema.string()),
            ("generation", Schema.string("production years, for example 2015-23")),
            ("clues", Schema.array(of: Schema.string())),
            ("confidence", Schema.number("0 to 1")),
        ])
        let request = VisionRequest(prompt: prompt, jpegs: [jpeg], schema: schema, maxOutputTokens: 400, mediaResolution: media)
        return try await route.send(request).decode(HostGuess.self)
    }

    private static func queryScene(route: VisionRoute, frame: CGImage, media: String?) async throws -> [SceneItem] {
        guard let jpeg = GeminiClient.jpeg(from: frame, maxDimension: 768, quality: 0.7) else { throw VisionError.decoding }

        let prompt = """
        You are the scene analysis module of a camera app. Pick up to 4 distinct, interesting things in this image that are NOT vehicles and NOT people: trees, sky or sun, buildings, signs, street furniture, animals.
        For each give: label as a short plain name in 1 to 3 words (for example "Deciduous tree", "Brick building", "Street lamp"), exactly 2 short facts (at most 28 characters each), and box_2d as [ymin, xmin, ymax, xmax] on a 0 to 1000 scale, and confidence from 0 to 1 for how sure you are of the label. Skip anything you are not sure about.
        Never read licence plates or identify people.
        """
        let item = Schema.object([
            ("label", Schema.string()),
            ("facts", Schema.array(of: Schema.string())),
            ("box_2d", Schema.array(of: Schema.integer())),
            ("confidence", Schema.number("0 to 1")),
        ])
        let request = VisionRequest(prompt: prompt, jpegs: [jpeg], schema: Schema.array(of: item), maxOutputTokens: 700, mediaResolution: media)
        return try await route.send(request).decode([SceneItem].self)
    }

    // MARK: Rate limiting and queue

    /// Image token budget on the free tier; the paid tier keeps the model default.
    static func res(_ level: String) -> String? { Settings.apiTier == .free ? level : nil }

    func enqueue(_ job: Job) {
        insert(job, front: false)
        let cap = quota.isFree ? 8 : 40
        while queue.count > cap, let last = queue.popLast() { last.onStale() }
        pump()
    }

    /// Keeps the queue ordered by kind (locked first, host last); first in, first out within a kind.
    private func insert(_ job: Job, front: Bool) {
        let index = queue.firstIndex(where: { front ? $0.kind >= job.kind : $0.kind > job.kind }) ?? queue.count
        queue.insert(job, at: index)
    }

    func usableRoutes(kind: IntelKind, strong: Bool = false, now: CFTimeInterval = CACurrentMediaTime()) -> [VisionRoute] {
        VisionRouting.routes(strong: strong).filter {
            !$0.key.isEmpty && !quota.isBlocked($0.quotaKey, now: now) && quota.policyAllows(kind, model: $0.quotaKey)
        }
    }

    private func choose(for job: Job, now: CFTimeInterval) -> (route: VisionRoute?, wait: TimeInterval?) {
        var wait: TimeInterval?
        for route in job.routes {
            switch quota.admit(model: route.quotaKey, kind: job.kind, now: now) {
            case .go:
                return (route, nil)
            case .deny:
                continue
            case .wait(let seconds):
                wait = min(wait ?? seconds, seconds)
                if !quota.isBlocked(route.quotaKey, now: now) { return (nil, wait) }
            }
        }
        return (nil, wait)
    }

    /// Starts the most important job the quota manager lets through. Called on every enqueue, completion and tick.
    private func pump() {
        let now = CACurrentMediaTime()
        var i = 0
        while i < queue.count {
            let job = queue[i]
            if job.expires <= now || job.isStale() {
                queue.remove(at: i)
                job.onStale()
            } else {
                i += 1
            }
        }
        guard !queue.isEmpty, inFlight < Self.maxInFlight else { return }

        var wait: TimeInterval?
        if now < netBlockedUntil {
            wait = netBlockedUntil - now
        } else if now < lastStart + Self.minRequestGap {
            wait = lastStart + Self.minRequestGap - now
        } else {
            var index = 0
            while index < queue.count {
                let job = queue[index]
                let choice = choose(for: job, now: now)
                if let route = choice.route {
                    queue.remove(at: index)
                    start(job, route: route, now: now)
                    pump()
                    return
                } else if let seconds = choice.wait {
                    wait = min(wait ?? seconds, seconds)
                    index += 1
                } else {
                    queue.remove(at: index)
                    job.onStale()
                }
            }
        }

        if let wait, !pumpScheduled {
            pumpScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + min(max(wait, 0.05), 2)) { [weak self] in
                self?.pumpScheduled = false
                self?.pump()
            }
        }
    }

    private func start(_ job: Job, route: VisionRoute, now: CFTimeInterval) {
        inFlight += 1
        lastStart = now
        quota.started(model: route.quotaKey)
        Task { [weak self] in
            do {
                try await job.work(route)
                await MainActor.run { self?.jobSucceeded(job, route: route) }
            } catch {
                await MainActor.run { self?.jobFailed(job, route: route, error: error) }
            }
        }
    }

    private func jobSucceeded(_ job: Job, route: VisionRoute) {
        inFlight -= 1
        quota.finished(model: route.quotaKey)
        quota.succeeded(model: route.quotaKey)
        lastErrors[route.provider] = nil
        refreshStatus()
        pump()
    }

    private func jobFailed(_ job: Job, route: VisionRoute, error: Error) {
        inFlight -= 1
        quota.finished(model: route.quotaKey)
        let now = CACurrentMediaTime()
        let name = route.provider.displayName
        let hasBackup = job.routes.contains { $0.quotaKey != route.quotaKey }
        var retry = false

        if let failure = error as? VisionError {
            switch failure {
            case .rateLimited(let retryAfter):
                quota.rateLimited(model: route.quotaKey, retryDelay: retryAfter, daily: false, now: now)
                lastErrors[route.provider] = "\(name) rate limited"
                retry = true
            case .dailyQuota:
                quota.rateLimited(model: route.quotaKey, retryDelay: nil, daily: true, now: now)
                lastErrors[route.provider] = nil
                retry = hasBackup
            case .verifyRequired:
                quota.needsVerification(now: now)
                lastErrors[route.provider] = nil
                retry = true
            case .server:
                quota.backOff(model: route.quotaKey, now: now)
                lastErrors[route.provider] = "\(name) unavailable"
                retry = true
            case .offline:
                netBlockedUntil = now + 3
                lastErrors[route.provider] = "Offline"
                retry = true
            case .timeout:
                lastErrors[route.provider] = "\(name) unavailable"
                retry = true
            case .noKey:
                lastErrors[route.provider] = route.provider.missingKeyText
                retry = hasBackup
            case .badKey:
                lastErrors[route.provider] = "\(name) key rejected"
                if hasBackup { quota.block(model: route.quotaKey, for: 60, now: now) }
                retry = hasBackup
            case .noCredits:
                lastErrors[route.provider] = "\(name) needs credits"
                if hasBackup { quota.block(model: route.quotaKey, for: 300, now: now) }
                retry = hasBackup
            case .formatError:
                lastErrors[route.provider] = "\(name) request format error"
                if hasBackup { quota.block(model: route.quotaKey, for: 60, now: now) }
                retry = hasBackup
            default:
                lastErrors[route.provider] = "\(name) error"
            }
        } else {
            lastErrors[route.provider] = "\(name) error"
        }

        if retry, job.attempts + 1 < Self.maxAttempts {
            var again = job
            again.attempts += 1
            insert(again, front: true)
        } else {
            job.onFail()
        }
        refreshStatus()
        pump()
    }

    private func tick() {
        let now = CACurrentMediaTime()
        // The camera never answered the frame request: give up and try again later.
        if sceneBusy, !sceneQueued, now - lastSceneAt > 2 { sceneBusy = false }
        if hostBusy, !hostQueued, now - lastHostAt > 2 { hostBusy = false }
        if callouts.contains(where: { $0.expires <= now }) {
            callouts = callouts.filter { $0.expires > now }
        }
        reconsiderVehicles()
        if !lastErrors.isEmpty, inFlight == 0, queue.isEmpty, now - lastStart > 10 {
            for (provider, _) in lastErrors {
                let route = provider == .gemini ? VisionRouting.gemini() : VisionRouting.openRouter()
                if !quota.isBlocked(route.quotaKey, now: now) { lastErrors[provider] = nil }
            }
        }
        pump()
        refreshStatus()
    }


    private func issue(for route: VisionRoute, now: CFTimeInterval) -> String? {
        let name = route.provider.displayName
        if route.key.isEmpty { return route.provider.missingKeyText }
        if !online { return "Offline" }
        if route.provider == .gemini, quota.verifyRequired { return "Verify your account in AI Studio" }
        if quota.isExhausted(route.quotaKey) { return "\(name) limit reached, resets at \(quota.resetTime(for: route.quotaKey))" }
        if quota.blockedUntil(route.quotaKey) > now, lastErrors[route.provider] == "\(name) rate limited" { return "\(name) rate limited" }
        return lastErrors[route.provider]
    }

    private func refreshStatus() {
        let now = CACurrentMediaTime()
        let routes = VisionRouting.routes()
        let issue: String?
        if !Settings.intelEnabled {
            issue = nil
        } else if let primary = routes.first, let problem = self.issue(for: primary, now: now) {
            if problem == "Offline" {
                issue = problem
            } else if routes.count > 1, let backup = self.issue(for: routes[1], now: now) {
                issue = "\(problem); \(backup)"
            } else if routes.count > 1 {
                issue = "\(problem), using \(routes[1].provider.displayName)"
            } else {
                issue = problem
            }
        } else {
            issue = nil
        }
        if issue != intelIssue { intelIssue = issue }

        var models = [routes[0].quotaKey]
        if Settings.aiProvider == .gemini, Settings.escalationEnabled { models.append(Settings.effectiveEscalationModel) }
        let badge = quota.badge(models: models)
        let text = badge?.text ?? ""
        let fraction = badge?.fraction ?? 1
        if text != quotaBadge { quotaBadge = text }
        if fraction != quotaFraction { quotaFraction = fraction }
    }
}
