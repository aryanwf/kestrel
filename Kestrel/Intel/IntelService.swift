import Foundation
import Observation
import CoreGraphics
import QuartzCore
import Network
import Vision

struct VehicleIntel: Equatable {
    enum State { case pending, partial, resolved, unresolved }

    var state: State = .pending
    var stage: VehicleStage = .pending
    var make = ""
    var model = ""
    var trim = ""

    var generation = ""

    var years = ""

    var generationConfidence: Double = 0
    var body = ""
    var color = ""

    var confidence: Double = 0

    var confirmed = false

    var badge: String?
    var spec: VehicleSpec?

    var alternatives: [VehicleAlternative] = []

    var agreeing = 0

    var display = "ID PENDING"

    var boxLine = "ID PENDING"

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

    let label: String
    let description: String
    let manual: Bool
}

struct SceneCallout: Identifiable, Equatable {
    let id = UUID()

    let label: String
    let facts: [String]

    let rect: CGRect
    let created: CFTimeInterval
    let expires: CFTimeInterval

    var confidence: Double = 0
}

struct TargetIdent: Equatable {
    var label: String
    var detail: String
    var confidence: Double
}

protocol TargetLockDriving: AnyObject {
    var hasActiveLock: Bool { get }

    @discardableResult func lockTrack(displayID: String, watchLabel: String?) -> Bool
    func unlockTarget()
}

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

@Observable
final class IntelService {
    var vehicles: [String: VehicleIntel] = [:]
    private(set) var target: IntelTarget?
    private(set) var callouts: [SceneCallout] = []

    private(set) var intelIssue: String? = "No Gemini API key"

    private(set) var quotaBadge = ""

    private(set) var quotaFraction = 1.0
    private(set) var lockedTrackID: String?

    private(set) var targetIdents: [Int: TargetIdent] = [:]
    @ObservationIgnored weak var lockDriver: TargetLockDriving?

    private(set) var host = HostVehicleState()

    static let calloutLifetime: CFTimeInterval = 5
    private static var sceneInterval: CFTimeInterval { QuotaManager.shared.isFree ? 18 : 5 }
    private static let minRequestGap: CFTimeInterval = 0.34
    private static let maxInFlight = 2
    private static let maxAttempts = 3

    struct Job {
        let kind: IntelKind
        let routes: [VisionRoute]
        var attempts = 0
        let expires: CFTimeInterval
        let isStale: () -> Bool

        let onStale: () -> Void
        let work: (VisionRoute) async throws -> Void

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
    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var inFlight = 0
    @ObservationIgnored private var lastStart: CFTimeInterval = 0

    @ObservationIgnored var netBlockedUntil: CFTimeInterval = 0
    @ObservationIgnored private var pumpScheduled = false
    @ObservationIgnored private var lastErrors: [VisionProviderID: String] = [:]
    @ObservationIgnored var online = true

    @ObservationIgnored var dossiers: [String: VehicleDossier] = [:]
    @ObservationIgnored var watchHits: [String: IntelTarget] = [:]
    @ObservationIgnored var lastWatchHit: String?
    @ObservationIgnored private var identifiedLocks: Set<Int> = []

    @ObservationIgnored private var sceneBusy = false
    @ObservationIgnored private var sceneQueued = false
    @ObservationIgnored private var sceneGrabID = 0
    @ObservationIgnored private var lastSceneAt: CFTimeInterval = 0

    @ObservationIgnored private var evidence = HostEvidence()
    @ObservationIgnored private var hostActive = false
    @ObservationIgnored private var hostBusy = false
    @ObservationIgnored private var hostQueued = false
    @ObservationIgnored private var hostGrabID = 0
    @ObservationIgnored private var lastHostAt: CFTimeInterval = 0
    @ObservationIgnored private var hostStart: CFTimeInterval = 0
    private static var hostInterval: CFTimeInterval { QuotaManager.shared.isFree ? 12 : 4 }
    private static var hostConfirmedInterval: CFTimeInterval { QuotaManager.shared.isFree ? 60 : 20 }

    private let monitor = NWPathMonitor()
    @ObservationIgnored private var timer: Timer?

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

    func toggleLock(trackID: String) {
        if lockedTrackID == trackID { unlock() } else { lock(trackID: trackID) }
    }

    func trackEnded(_ trackID: String) {
        finishVehicle(trackID)
        watchHits[trackID] = nil
        if lockedTrackID == trackID { lockedTrackID = nil }
        refreshTarget()
    }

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

    func hostTick(requestFrame: (_ deliver: @escaping (CGImage?) -> Void) -> Void) {
        guard Settings.hostVehicleMode else {
            if hostActive { resetHost() }
            return
        }
        hostActive = true
        guard Settings.intelEnabled, !hostBusy else { return }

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

    static func res(_ level: String) -> String? { Settings.apiTier == .free ? level : nil }

    func enqueue(_ job: Job) {
        insert(job, front: false)
        let cap = quota.isFree ? 8 : 40
        while queue.count > cap, let last = queue.popLast() { last.onStale() }
        pump()
    }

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
