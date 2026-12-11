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
    @Published private(set) var intelStatus = "INTEL // NO KEY"
    /// Plain-words problem with the Gemini connection (`No Gemini API key`, `Gemini limit reached`); nil when all is well.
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
    private static var sceneInterval: CFTimeInterval { Settings.apiTier == .free ? 18 : 5 }
    private static let minRequestGap: CFTimeInterval = 0.34
    private static let maxInFlight = 2
    private static let maxAttempts = 3

    let client = GeminiClient(timeout: 8)
    /// Multi-image and thinking requests need longer.
    let strongClient = GeminiClient(timeout: 16)

    /// One Gemini request waiting for its turn. The queue is ordered by `kind`; stale jobs are dropped unsent.
    struct Job {
        let kind: IntelKind
        let model: String
        var attempts = 0
        let expires: CFTimeInterval
        let isStale: () -> Bool
        /// Called instead of sending when the job is dropped unsent (stale, expired, quota used up).
        let onStale: () -> Void
        let work: () async throws -> Void
        /// Called when the job failed for good.
        let onFail: () -> Void

        init(kind: IntelKind, model: String, ttl: CFTimeInterval = 25, isStale: @escaping () -> Bool = { false },
             onStale: @escaping () -> Void = {}, work: @escaping () async throws -> Void, onFail: @escaping () -> Void) {
            self.kind = kind
            self.model = model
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
    private var lastError: String?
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
    private static var hostInterval: CFTimeInterval { Settings.apiTier == .free ? 12 : 4 }
    private static var hostConfirmedInterval: CFTimeInterval { Settings.apiTier == .free ? 60 : 20 }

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
        let key = Settings.geminiApiKey
        let model = Settings.geminiModel
        guard !key.isEmpty, quota.policyAllows(.locked, model: model) else { return false }
        identifiedLocks.insert(lockID)

        let client = self.client
        let media = Self.res(GeminiClient.mediumRes)
        enqueue(Job(kind: .locked, model: model, ttl: 40, work: { [weak self] in
            let guess = try await IntelService.queryTarget(client: client, key: key, model: model, crop: crop, media: media)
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
        guard Settings.intelEnabled, Settings.sceneCalloutsEnabled, !sceneBusy else { return }
        let key = Settings.geminiApiKey
        guard !key.isEmpty, online else { return }
        let now = CACurrentMediaTime()
        let model = Settings.geminiModel
        guard now - lastSceneAt >= Self.sceneInterval, !quota.isBlocked(model, now: now),
              quota.policyAllows(.scene, model: model), now >= netBlockedUntil else { return }

        lastSceneAt = now
        sceneBusy = true
        sceneGrabID += 1
        let grabID = sceneGrabID
        requestFrame { [weak self] image in
            DispatchQueue.main.async { self?.sceneFrameArrived(image, grabID: grabID, key: key) }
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
        let key = Settings.geminiApiKey
        // The on-device model is used when the cloud is not an option or is running low.
        let model = Settings.geminiModel
        let now = CACurrentMediaTime()
        let cloudOK = !key.isEmpty && online && quota.policyAllows(.host, model: model) && !quota.isBlocked(model, now: now)
            && now >= netBlockedUntil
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
            DispatchQueue.main.async { self?.hostFrameArrived(image, grabID: grabID, key: key, local: local) }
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

    private func hostFrameArrived(_ image: CGImage?, grabID: Int, key: String, local: Bool) {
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
        let model = Settings.geminiModel
        let client = self.client
        let media = Self.res(GeminiClient.mediumRes)
        let reset: () -> Void = { [weak self] in
            self?.hostBusy = false
            self?.hostQueued = false
        }
        enqueue(Job(kind: .host, model: model, ttl: 12, isStale: { !Settings.hostVehicleMode || !Settings.intelEnabled }, onStale: reset, work: { [weak self] in
            let guess = try await IntelService.queryHost(client: client, key: key, model: model, frame: image, media: media)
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

    private func sceneFrameArrived(_ image: CGImage?, grabID: Int, key: String) {
        guard grabID == sceneGrabID, sceneBusy, !sceneQueued else { return }
        guard let image else {
            sceneBusy = false
            lastSceneAt = CACurrentMediaTime() - Self.sceneInterval + 0.5
            return
        }
        sceneQueued = true
        let model = Settings.geminiModel
        let client = self.client
        let media = Self.res(GeminiClient.lowRes)
        let reset: () -> Void = { [weak self] in
            self?.sceneBusy = false
            self?.sceneQueued = false
        }
        enqueue(Job(kind: .scene, model: model, ttl: 10, isStale: { !Settings.sceneCalloutsEnabled || !Settings.intelEnabled }, onStale: reset, work: { [weak self] in
            let items = try await IntelService.queryScene(client: client, key: key, model: model, frame: image, media: media)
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

    private static func queryTarget(client: GeminiClient, key: String, model: String, crop: CGImage, media: String?) async throws -> TargetGuess {
        guard let jpeg = GeminiClient.jpeg(from: crop, maxDimension: 384, quality: 0.7) else { throw GeminiError.decoding }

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
        let text = try await client.generate(apiKey: key, model: model, prompt: prompt, jpeg: jpeg, schema: schema, maxOutputTokens: 200, mediaResolution: media)
        guard let data = text.data(using: .utf8), let guess = try? JSONDecoder().decode(TargetGuess.self, from: data) else {
            throw GeminiError.decoding
        }
        return guess
    }

    private static func queryHost(client: GeminiClient, key: String, model: String, frame: CGImage, media: String?) async throws -> HostGuess {
        guard let jpeg = GeminiClient.jpeg(from: frame, maxDimension: 768, quality: 0.7) else { throw GeminiError.decoding }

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
        let text = try await client.generate(apiKey: key, model: model, prompt: prompt, jpeg: jpeg, schema: schema, maxOutputTokens: 400, mediaResolution: media)
        guard let data = text.data(using: .utf8), let guess = try? JSONDecoder().decode(HostGuess.self, from: data) else {
            throw GeminiError.decoding
        }
        return guess
    }

    private static func queryScene(client: GeminiClient, key: String, model: String, frame: CGImage, media: String?) async throws -> [SceneItem] {
        guard let jpeg = GeminiClient.jpeg(from: frame, maxDimension: 768, quality: 0.7) else { throw GeminiError.decoding }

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
        let text = try await client.generate(apiKey: key, model: model, prompt: prompt, jpeg: jpeg, schema: Schema.array(of: item), maxOutputTokens: 700, mediaResolution: media)
        guard let data = text.data(using: .utf8), let items = try? JSONDecoder().decode([SceneItem].self, from: data) else {
            throw GeminiError.decoding
        }
        return items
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
                switch quota.admit(model: job.model, kind: job.kind, now: now) {
                case .deny:
                    queue.remove(at: index)
                    job.onStale()
                case .wait(let seconds):
                    wait = min(wait ?? seconds, seconds)
                    index += 1
                case .go:
                    queue.remove(at: index)
                    start(job, now: now)
                    pump()
                    return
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

    private func start(_ job: Job, now: CFTimeInterval) {
        inFlight += 1
        lastStart = now
        quota.started(model: job.model)
        Task { [weak self] in
            do {
                try await job.work()
                await MainActor.run { self?.jobSucceeded(job) }
            } catch {
                await MainActor.run { self?.jobFailed(job, error: error) }
            }
        }
    }

    private func jobSucceeded(_ job: Job) {
        inFlight -= 1
        quota.finished(model: job.model)
        quota.succeeded(model: job.model)
        lastError = nil
        refreshStatus()
        pump()
    }

    private func jobFailed(_ job: Job, error: Error) {
        inFlight -= 1
        quota.finished(model: job.model)
        let now = CACurrentMediaTime()
        var retry = false

        if let gemini = error as? GeminiError {
            switch gemini {
            case .rateLimited(let retryAfter, let daily):
                quota.rateLimited(model: job.model, retryDelay: retryAfter, daily: daily, now: now)
                lastError = daily ? nil : "INTEL // RATE LIMITED"
                retry = !daily
            case .verifyRequired:
                quota.needsVerification(now: now)
                lastError = nil
                retry = true
            case .server:
                quota.backOff(model: job.model, now: now)
                lastError = "INTEL // SERVER ERROR"
                retry = true
            case .offline:
                netBlockedUntil = now + 3
                lastError = "INTEL // OFFLINE"
                retry = true
            case .timeout:
                lastError = "INTEL // TIMEOUT"
                retry = true
            case .noKey:
                lastError = "INTEL // NO KEY"
            case .formatError:
                lastError = "INTEL // API FORMAT ERROR"
            case .http where gemini.isBadKey:
                lastError = "INTEL // BAD KEY"
            default:
                lastError = "INTEL // ERROR"
            }
        } else {
            lastError = "INTEL // ERROR"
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
        if lastError != nil, !quota.isBlocked(Settings.geminiModel, now: now), inFlight == 0, queue.isEmpty, now - lastStart > 10 {
            lastError = nil
        }
        pump()
        refreshStatus()
    }

    /// Plain words for a status line that means something is wrong; nil when it does not.
    static func issue(for status: String) -> String? {
        switch status {
        case "INTEL // ONLINE", "INTEL // OFF": return nil
        case "INTEL // NO KEY": return "No Gemini API key"
        case "INTEL // OFFLINE": return "Offline"
        case "INTEL // RATE LIMITED": return "Gemini rate limited"
        case "INTEL // VERIFY ACCOUNT IN AI STUDIO": return "Verify your account in AI Studio"
        case "INTEL // BAD KEY": return "Gemini key rejected"
        case "INTEL // SERVER ERROR", "INTEL // TIMEOUT": return "Gemini unavailable"
        default: return status.hasPrefix("INTEL // DAILY QUOTA") ? "Gemini limit reached" : "Gemini error"
        }
    }

    private func refreshStatus() {
        let primary = Settings.geminiModel
        let status: String
        if !Settings.intelEnabled {
            status = "INTEL // OFF"
        } else if Settings.geminiApiKey.isEmpty {
            status = "INTEL // NO KEY"
        } else if !online {
            status = "INTEL // OFFLINE"
        } else if quota.verifyRequired {
            status = "INTEL // VERIFY ACCOUNT IN AI STUDIO"
        } else if quota.isExhausted(primary) {
            status = "INTEL // DAILY QUOTA USED \u{2014} RESETS \(quota.resetText)"
        } else if quota.blockedUntil(primary) > CACurrentMediaTime(), lastError == "INTEL // RATE LIMITED" {
            status = "INTEL // RATE LIMITED"
        } else if let lastError {
            status = lastError
        } else {
            status = "INTEL // ONLINE"
        }
        if status != intelStatus { intelStatus = status }
        let issue = Self.issue(for: status)
        if issue != intelIssue { intelIssue = issue }

        var models = [primary]
        if Settings.escalationEnabled { models.append(Settings.effectiveEscalationModel) }
        let badge = quota.badge(models: models)
        let text = badge?.text ?? ""
        let fraction = badge?.fraction ?? 1
        if text != quotaBadge { quotaBadge = text }
        if fraction != quotaFraction { quotaFraction = fraction }
    }
}