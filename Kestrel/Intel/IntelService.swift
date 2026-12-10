import Foundation
import CoreGraphics
import QuartzCore
import Network
import Vision

// MARK: - Published value types

struct VehicleIntel: Equatable {
    enum State { case pending, partial, resolved, unresolved }

    var state: State = .pending
    var make = ""
    var model = ""
    var generation = ""
    var body = ""
    var color = ""
    var confidence: Double = 0
    /// Badge word read on the vehicle, if any.
    var badge: String?

    /// HUD text: `NISSAN ROGUE SPORT // 2017-22`, `NISSAN ?`, `ID PENDING` or `UNRESOLVED`.
    var display: String {
        switch state {
        case .pending: return "ID PENDING"
        case .unresolved: return "UNRESOLVED"
        case .partial: return "\(make.uppercased()) ?"
        case .resolved:
            var text = "\(make) \(model)".trimmingCharacters(in: .whitespaces).uppercased()
            if !generation.isEmpty { text += " // \(generation.uppercased())" }
            return text
        }
    }
}

struct IntelTarget: Equatable {
    let trackID: String
    /// Watchlist label (for example `PROBABLYROADLEGAL`) or `MANUAL LOCK`.
    let label: String
    let description: String
    let manual: Bool
}

struct SceneCallout: Identifiable, Equatable {
    let id = UUID()
    /// For example `NATURE // DECIDUOUS`.
    let label: String
    let facts: [String]
    /// Normalized rect, top-left origin, relative to the upright camera frame.
    let rect: CGRect
    let created: CFTimeInterval
    let expires: CFTimeInterval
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

private struct VehicleGuess: Decodable {
    let make: String?
    let model: String?
    let generation: String?
    let body: String?
    let color: String?
    let confidence: Double?
    let watchlistMatch: Int?
    let watchlistReason: String?

    enum CodingKeys: String, CodingKey {
        case make, model, generation, body, color, confidence
        case watchlistMatch = "watchlist_match"
        case watchlistReason = "watchlist_reason"
    }
}

private struct SceneItem: Decodable {
    let label: String?
    let facts: [String]?
    let box: [Double]?

    enum CodingKeys: String, CodingKey {
        case label, facts
        case box = "box_2d"
    }
}

// MARK: - Service

/// Cloud + on-device vehicle intel. Call every method on the main thread; all network and OCR work
/// runs off the main thread and results are applied back on main.
final class IntelService: ObservableObject {
    @Published private(set) var vehicles: [String: VehicleIntel] = [:]
    @Published private(set) var target: IntelTarget?
    @Published private(set) var callouts: [SceneCallout] = []
    @Published private(set) var intelStatus = "INTEL // NO KEY"
    @Published private(set) var lockedTrackID: String?
    /// Gemini's answer for the locked object, by lock id (`TargetLockState.id`).
    @Published private(set) var targetIdents: [Int: TargetIdent] = [:]
    weak var lockDriver: TargetLockDriving?
    /// Host vehicle mode: evidence about the car the phone is in.
    @Published private(set) var host = HostVehicleState()

    static let calloutLifetime: CFTimeInterval = 5
    private static let sceneInterval: CFTimeInterval = 5
    private static let minRequestGap: CFTimeInterval = 0.34
    private static let maxInFlight = 2
    private static let maxAttempts = 3

    private let client = GeminiClient(timeout: 8)

    private struct Job {
        let priority: Int
        var attempts = 0
        let work: () async throws -> Void
        let onFail: () -> Void
    }

    private var queue: [Job] = []
    private var inFlight = 0
    private var lastStart: CFTimeInterval = 0
    private var blockedUntil: CFTimeInterval = 0
    private var backoff: CFTimeInterval = 0
    private var pumpScheduled = false
    private var lastError: String?
    private var online = true

    private var attempts: [String: Int] = [:]
    private var geminiQueries: [String: Int] = [:]
    private var busyTracks: Set<String> = []
    private var guesses: [String: VehicleGuess] = [:]
    private var badges: [String: BadgeHit] = [:]
    private var watchHits: [String: IntelTarget] = [:]
    private var lastWatchHit: String?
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
    private static let hostInterval: CFTimeInterval = 4
    private static let hostConfirmedInterval: CFTimeInterval = 20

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

    /// Identify a vehicle track. Runs badge OCR on device and, with an API key, one Gemini call.
    /// Results are cached per track id; at most 2 queries per track. Pass `betterView: true` when the
    /// new crop is clearly better than the previous one (the 2nd query only runs if confidence < 0.6).
    /// Returns true when the crop was accepted (a query was started).
    @discardableResult
    func identifyVehicle(trackID: String, crop: CGImage, betterView: Bool = false) -> Bool {
        guard Settings.intelEnabled, !busyTracks.contains(trackID) else { return false }
        let key = Settings.geminiApiKey
        let used = attempts[trackID] ?? 0
        if used >= 2 { return false }
        if used == 1 {
            let confidence = vehicles[trackID]?.confidence ?? 0
            let newKeyAvailable = !key.isEmpty && (geminiQueries[trackID] ?? 0) == 0
            guard (betterView && confidence < 0.6) || newKeyAvailable else { return false }
        }

        attempts[trackID] = used + 1
        busyTracks.insert(trackID)
        if vehicles[trackID] == nil { vehicles[trackID] = VehicleIntel() }

        let model = Settings.geminiModel
        let watch = Settings.watchlist
        let client = self.client

        Task.detached(priority: .utility) { [weak self] in
            let badge = BadgeOCR.read(crop)
            await MainActor.run { self?.applyBadge(trackID: trackID, badge: badge) }

            guard !key.isEmpty else {
                await MainActor.run { self?.busyTracks.remove(trackID) }
                return
            }
            await MainActor.run {
                self?.geminiQueries[trackID, default: 0] += 1
                self?.enqueue(Job(priority: 0, work: {
                    let guess = try await IntelService.queryVehicle(client: client, key: key, model: model, crop: crop, watch: watch)
                    await MainActor.run { self?.applyGuess(trackID: trackID, guess: guess, watch: watch) }
                }, onFail: {
                    self?.busyTracks.remove(trackID)
                }))
            }
        }
        return true
    }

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
        guard !key.isEmpty else { return false }
        identifiedLocks.insert(lockID)

        let model = Settings.geminiModel
        let client = self.client
        enqueue(Job(priority: 0, work: { [weak self] in
            let guess = try await IntelService.queryTarget(client: client, key: key, model: model, crop: crop)
            await MainActor.run { self?.applyTargetGuess(lockID: lockID, guess: guess) }
        }, onFail: {}))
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
        guard now - lastSceneAt >= Self.sceneInterval, blockedUntil <= now else { return }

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
        // The on-device model is only used when the cloud is not an option.
        let local = (key.isEmpty || !online) && OnDeviceVehicleID.isAvailable
        guard local || (!key.isEmpty && online) else { return }
        let now = CACurrentMediaTime()
        let interval = host.confirmed ? Self.hostConfirmedInterval : Self.hostInterval
        guard now - lastHostAt >= interval, blockedUntil <= now else { return }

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
        enqueue(Job(priority: 1, work: { [weak self] in
            let guess = try await IntelService.queryHost(client: client, key: key, model: model, frame: image)
            await MainActor.run { self?.applyHost(guess) }
        }, onFail: { [weak self] in
            self?.hostBusy = false
            self?.hostQueued = false
        }))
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
        enqueue(Job(priority: 1, work: { [weak self] in
            let items = try await IntelService.queryScene(client: client, key: key, model: model, frame: image)
            await MainActor.run { self?.applyScene(items) }
        }, onFail: { [weak self] in
            self?.sceneBusy = false
            self?.sceneQueued = false
        }))
    }

    // MARK: Applying results (main thread)

    private func applyBadge(trackID: String, badge: BadgeHit?) {
        if let badge { badges[trackID] = badge }
        if guesses[trackID] == nil, badges[trackID] == nil, (attempts[trackID] ?? 0) <= 1 {
            // nothing known yet, keep ID PENDING
            return
        }
        rebuild(trackID)
    }

    private func applyGuess(trackID: String, guess: VehicleGuess, watch: [WatchItem]) {
        busyTracks.remove(trackID)
        guesses[trackID] = guess
        rebuild(trackID)

        if let index = guess.watchlistMatch, watch.indices.contains(index), (guess.confidence ?? 0) >= 0.5 {
            let item = watch[index]
            watchHits[trackID] = IntelTarget(
                trackID: trackID,
                label: item.label.isEmpty ? "WATCHLIST" : item.label.uppercased(),
                description: item.description,
                manual: false
            )
            lastWatchHit = trackID
            // A match locks on automatically, unless the user already has a target.
            if let driver = lockDriver, !driver.hasActiveLock {
                driver.lockTrack(displayID: trackID, watchLabel: watchHits[trackID]?.label)
            }
        } else if (guess.watchlistMatch ?? -1) < 0 {
            watchHits[trackID] = nil
        }
        refreshTarget()
    }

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
                label: label.uppercased(),
                facts: Array((item.facts ?? []).prefix(2)).map { $0.uppercased() },
                rect: CGRect(x: xmin, y: ymin, width: xmax - xmin, height: ymax - ymin),
                created: now,
                expires: now + Self.calloutLifetime
            ))
        }
        callouts = result
    }

    private func rebuild(_ trackID: String) {
        var intel = IntelService.combine(guess: guesses[trackID], badge: badges[trackID])
        if intel.state == .pending, guesses[trackID] != nil { intel.state = .unresolved }
        vehicles[trackID] = intel
        if lockedTrackID == trackID || watchHits[trackID] != nil { refreshTarget() }
    }

    private func refreshTarget() {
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

    // MARK: Combining badge + Gemini

    private static func combine(guess: VehicleGuess?, badge: BadgeHit?) -> VehicleIntel {
        var intel = VehicleIntel()
        intel.badge = badge?.text

        guard let guess else {
            guard let badge else { return intel }
            intel.make = badge.make
            if let model = badge.model {
                intel.model = model
                intel.state = .resolved
                intel.confidence = 0.7
            } else {
                intel.state = .partial
                intel.confidence = 0.5
            }
            return intel
        }

        let make = BadgeTable.normalizeMake(clean(guess.make))
        let model = clean(guess.model).uppercased()
        var confidence = min(max(guess.confidence ?? 0, 0), 1)

        if make.isEmpty {
            if let badge {
                intel.make = badge.make
                intel.model = badge.model ?? ""
                intel.state = badge.model == nil ? .partial : .resolved
                intel.confidence = badge.model == nil ? 0.5 : 0.7
            } else {
                intel.state = .unresolved
            }
            return intel
        }

        if let badge {
            if BadgeTable.normalizeMake(badge.make) == make {
                confidence = min(1, confidence + 0.15)
                if let badgeModel = badge.model {
                    if modelsAgree(model, badgeModel) { confidence = min(1, confidence + 0.15) } else if !model.isEmpty { confidence *= 0.8 }
                }
            } else {
                confidence *= 0.6
            }
        }

        intel.make = make
        intel.model = model
        intel.generation = clean(guess.generation)
        intel.body = clean(guess.body)
        intel.color = clean(guess.color)
        intel.confidence = confidence

        if confidence < 0.4 {
            intel.state = .unresolved
        } else {
            intel.state = model.isEmpty ? .partial : .resolved
        }
        return intel
    }

    private static func modelsAgree(_ a: String, _ b: String) -> Bool {
        let x = BadgeTable.strip(a)
        let y = BadgeTable.strip(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        return x == y || x.contains(y) || y.contains(x)
    }

    private static func clean(_ text: String?) -> String {
        let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "unknown", "n/a", "none", "null", "unsure", "?": return ""
        default: return value
        }
    }

    // MARK: Requests (off main)

    private static func queryVehicle(client: GeminiClient, key: String, model: String, crop: CGImage, watch: [WatchItem]) async throws -> VehicleGuess {
        guard let jpeg = GeminiClient.jpeg(from: crop, maxDimension: 384, quality: 0.7) else { throw GeminiError.decoding }

        var prompt = """
        Identify the road vehicle in this image: make, model, generation (production years such as "2005-13"), body style and body colour.
        Never read, guess or mention any plate text.
        Be honest: if the view is too far, dark or blurry to tell, give a low confidence and leave unknown fields empty. Do not guess.
        confidence is between 0 and 1.
        """
        if watch.isEmpty {
            prompt += "\nThere is no watchlist: set watchlist_match to -1 and watchlist_reason to an empty string."
        } else {
            prompt += "\nWatchlist (index: description):\n"
            for (index, item) in watch.enumerated() { prompt += "\(index): \(item.description)\n" }
            prompt += "Set watchlist_match to the index of the watchlist entry this vehicle clearly matches, otherwise -1. watchlist_reason is a short reason."
        }

        let schema = Schema.object([
            ("make", Schema.string()),
            ("model", Schema.string()),
            ("generation", Schema.string("production years, for example 2005-13")),
            ("body", Schema.string()),
            ("color", Schema.string()),
            ("confidence", Schema.number("0 to 1")),
            ("watchlist_match", Schema.integer("watchlist index or -1")),
            ("watchlist_reason", Schema.string()),
        ])

        let text = try await client.generate(apiKey: key, model: model, prompt: prompt, jpeg: jpeg, schema: schema, maxOutputTokens: 400)
        guard let data = text.data(using: .utf8), let guess = try? JSONDecoder().decode(VehicleGuess.self, from: data) else {
            throw GeminiError.decoding
        }
        return guess
    }

    private static func queryTarget(client: GeminiClient, key: String, model: String, crop: CGImage) async throws -> TargetGuess {
        guard let jpeg = GeminiClient.jpeg(from: crop, maxDimension: 384, quality: 0.7) else { throw GeminiError.decoding }

        let prompt = """
        Identify the single main object in this image, which a heads-up display has locked onto. It may be street furniture, a sign, a pole, a building part, a tree, a vehicle, an animal or anything else.
        label is a short name in 1 to 3 words, for example "street lamp", "bus shelter", "stop sign", "parked van".
        detail is at most 3 words about type or material, for example "cast iron", "red brick", "white, high roof".
        Never read licence plates or identify people. If the image is too small, blurry or unclear, leave label empty and use confidence 0. confidence is between 0 and 1.
        """
        let schema = Schema.object([
            ("label", Schema.string()),
            ("detail", Schema.string()),
            ("confidence", Schema.number("0 to 1")),
        ])
        let text = try await client.generate(apiKey: key, model: model, prompt: prompt, jpeg: jpeg, schema: schema, maxOutputTokens: 200)
        guard let data = text.data(using: .utf8), let guess = try? JSONDecoder().decode(TargetGuess.self, from: data) else {
            throw GeminiError.decoding
        }
        return guess
    }

    private static func queryHost(client: GeminiClient, key: String, model: String, frame: CGImage) async throws -> HostGuess {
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
        let text = try await client.generate(apiKey: key, model: model, prompt: prompt, jpeg: jpeg, schema: schema, maxOutputTokens: 400)
        guard let data = text.data(using: .utf8), let guess = try? JSONDecoder().decode(HostGuess.self, from: data) else {
            throw GeminiError.decoding
        }
        return guess
    }

    private static func queryScene(client: GeminiClient, key: String, model: String, frame: CGImage) async throws -> [SceneItem] {
        guard let jpeg = GeminiClient.jpeg(from: frame, maxDimension: 768, quality: 0.7) else { throw GeminiError.decoding }

        let prompt = """
        You are the scene analysis module of a heads-up display. Pick up to 4 distinct, interesting things in this image that are NOT vehicles and NOT people: trees, sky or sun, buildings, signs, street furniture, animals.
        For each give: label as "CATEGORY // TYPE" in capitals (for example "NATURE // DECIDUOUS"), exactly 2 short facts (at most 28 characters each), and box_2d as [ymin, xmin, ymax, xmax] on a 0 to 1000 scale.
        Never read licence plates or identify people.
        """
        let item = Schema.object([
            ("label", Schema.string()),
            ("facts", Schema.array(of: Schema.string())),
            ("box_2d", Schema.array(of: Schema.integer())),
        ])
        let text = try await client.generate(apiKey: key, model: model, prompt: prompt, jpeg: jpeg, schema: Schema.array(of: item), maxOutputTokens: 700)
        guard let data = text.data(using: .utf8), let items = try? JSONDecoder().decode([SceneItem].self, from: data) else {
            throw GeminiError.decoding
        }
        return items
    }

    // MARK: Rate limiting and queue

    private func enqueue(_ job: Job) {
        if let index = queue.firstIndex(where: { $0.priority > job.priority }) {
            queue.insert(job, at: index)
        } else {
            queue.append(job)
        }
        pump()
    }

    private func pump() {
        guard !queue.isEmpty, inFlight < Self.maxInFlight else { return }
        let now = CACurrentMediaTime()
        let wait = max(blockedUntil - now, lastStart + Self.minRequestGap - now)
        if wait > 0 {
            guard !pumpScheduled else { return }
            pumpScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.pumpScheduled = false
                self?.pump()
            }
            return
        }

        let job = queue.removeFirst()
        inFlight += 1
        lastStart = now
        Task { [weak self] in
            do {
                try await job.work()
                await MainActor.run { self?.jobSucceeded() }
            } catch {
                await MainActor.run { self?.jobFailed(job, error: error) }
            }
        }
        pump()
    }

    private func jobSucceeded() {
        inFlight -= 1
        backoff = 0
        lastError = nil
        refreshStatus()
        pump()
    }

    private func jobFailed(_ job: Job, error: Error) {
        inFlight -= 1
        let now = CACurrentMediaTime()
        var retry = false

        if let gemini = error as? GeminiError {
            switch gemini {
            case .rateLimited(let retryAfter):
                backoff = min(60, max(backoff * 2, 2))
                blockedUntil = now + max(backoff, retryAfter ?? 0)
                lastError = "INTEL // RATE LIMITED"
                retry = true
            case .server:
                backoff = min(60, max(backoff * 2, 2))
                blockedUntil = now + backoff
                lastError = "INTEL // SERVER ERROR"
                retry = true
            case .offline:
                blockedUntil = now + 3
                lastError = "INTEL // OFFLINE"
                retry = true
            case .timeout:
                lastError = "INTEL // TIMEOUT"
                retry = true
            case .noKey:
                lastError = "INTEL // NO KEY"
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
            queue.insert(again, at: 0)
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
        if lastError != nil, blockedUntil <= now, inFlight == 0, queue.isEmpty, now - lastStart > 10 {
            lastError = nil
        }
        refreshStatus()
    }

    private func refreshStatus() {
        let status: String
        if !Settings.intelEnabled {
            status = "INTEL // OFF"
        } else if Settings.geminiApiKey.isEmpty {
            status = "INTEL // NO KEY"
        } else if !online {
            status = "INTEL // OFFLINE"
        } else if blockedUntil > CACurrentMediaTime(), backoff > 0 {
            status = "INTEL // RATE LIMITED"
        } else if let lastError {
            status = lastError
        } else {
            status = "INTEL // ONLINE"
        }
        if status != intelStatus { intelStatus = status }
    }
}

// MARK: - Badge OCR

enum BadgeOCR {
    /// Fast on-device text recognition over a vehicle crop. Only badge words from
    /// `BadgeTable` are ever returned; other text is discarded.
    static func read(_ image: CGImage) -> BadgeHit? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.02
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return BadgeTable.match(lines: lines)
    }
}
