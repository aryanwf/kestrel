import Foundation
import CoreGraphics
import QuartzCore
import Vision

// MARK: - Per-vehicle state

/// Everything the intel service knows about one vehicle track. Main thread only.
final class VehicleDossier {
    var evidence: [VehicleEvidence] = []
    var fused = FusedVehicleID()
    let created = CACurrentMediaTime()
    /// Set when the track disappeared; the dossier is kept for a while in case the same car comes back.
    var endedAt: Double?
    var gallery: GallerySnapshot?
    var colour: String?
    var print: VNFeaturePrintObservation?

    // Cloud model (Gemini or OpenRouter)
    var nextAnswer = 1
    var geminiAnswers = 0
    var calls = 0
    var strongCalls = 0
    var busy = false
    var lastCallEnd: Double = 0
    var lastTier: VehicleTier = .lite
    /// Confidence the last Gemini answer reported.
    var lastReported: Double = 0
    var sentBestScore: Float = 0
    var watchCandidate = false

    // Badge OCR
    var ocrRuns = 0
    var ocrBusy = false
    var ocrScore: Float = 0
    var ocrWords: [String] = []
    var numberTexts: [String] = []
    var badge: BadgeHit?

    var classifierSignature = ""
    var reidApplied = false
    var onDeviceTried = false
    var storedSignature = ""
}

/// What badge OCR found on a crop.
struct BadgeReading {
    var badge: BadgeHit?
    var numbers: [ModelNumberParser.Hit] = []
    /// Trim and drivetrain words (`SPORT`, `AWD`, `XLE`); never other text, so plates are not passed on.
    var words: [String] = []
}

enum BadgeOCR {
    private static let trimWords: Set<String> = [
        "SE", "LE", "XLE", "XSE", "LX", "EX", "EXL", "SXT", "GT", "GTI", "TRD", "XLT", "LARIAT", "LIMITED", "TOURING",
        "PLATINUM", "SPORT", "PREMIUM", "DENALI", "RUBICON", "SAHARA", "HYBRID", "TURBO", "AWD", "4WD", "4X4", "V6", "V8",
        "HEMI", "ECOBOOST", "SHO", "SRT", "AMG", "QUATTRO", "XDRIVE", "SDRIVE", "4MATIC", "LONGITUDE", "LAREDO",
        "OVERLAND", "SLT", "SLE", "LT", "LTZ", "Z71", "STI", "WRX", "NISMO", "PRO", "TREMOR", "RAPTOR", "PLUG-IN",
    ]

    /// On-device text recognition over a vehicle crop. Only badge words, model numbers and trim words are returned;
    /// all other text (plates included) is discarded. `accurate` is slower and reads small lettering better.
    static func read(_ image: CGImage, accurate: Bool) -> BadgeReading {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = false
        request.minimumTextHeight = accurate ? 0.012 : 0.02
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return BadgeReading() }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }

        var reading = BadgeReading()
        reading.badge = BadgeTable.match(lines: lines)
        reading.numbers = ModelNumberParser.parse(lines: lines)
        for line in lines {
            for token in line.uppercased().split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-") }) {
                let word = String(token)
                if trimWords.contains(word), !reading.words.contains(word) { reading.words.append(word) }
            }
        }
        return reading
    }
}

// MARK: - Vehicle ID flow (main thread)

extension IntelService {
    static let maxVehicleCalls = 3
    static let maxPriorityVehicleCalls = 4

    /// Feed the latest gallery of a vehicle track. Cheap to call whenever the gallery changed: it updates the classifier
    /// and re-ID evidence, schedules badge OCR, and starts a Gemini query when the policy allows one.
    func updateVehicle(trackID: String, gallery: GallerySnapshot, colour: String?) {
        guard Settings.intelEnabled, !gallery.shots.isEmpty else { return }
        let d: VehicleDossier
        if let existing = dossiers[trackID] {
            d = existing
        } else {
            d = VehicleDossier()
            dossiers[trackID] = d
        }
        d.endedAt = nil
        d.gallery = gallery
        d.colour = colour
        if let print = gallery.bestPrint { d.print = print }
        if vehicles[trackID] == nil { vehicles[trackID] = VehicleIntel() }

        var changed = false
        if let cached = gallery.reid, !d.reidApplied {
            d.reidApplied = true
            d.evidence.append(.fromCache(cached))
            changed = true
        }
        let signature = gallery.classifier.prefix(5).map { "\($0.label.raw):\(Int($0.probability * 100))" }.joined(separator: ",")
        if signature != d.classifierSignature {
            d.classifierSignature = signature
            d.evidence.removeAll { $0.source == .classifier }
            d.evidence.append(contentsOf: VehicleEvidence.fromClassifier(gallery.classifier))
            changed = true
        }
        scheduleOCR(trackID: trackID, d: d, gallery: gallery)
        runOnDevice(trackID: trackID, d: d, gallery: gallery)
        if changed { refuse(trackID) }
        considerQuery(trackID: trackID, d: d)
    }

    /// The track is gone. Keeps what we learned for a while and remembers the ID for re-identification.
    func finishVehicle(_ trackID: String) {
        guard let d = dossiers[trackID] else { return }
        d.endedAt = CACurrentMediaTime()
        d.gallery = nil
    }

    /// Called twice a second: lets waiting vehicles escalate and drops old dossiers.
    func reconsiderVehicles() {
        guard !dossiers.isEmpty else { return }
        let now = CACurrentMediaTime()
        var waiting: [(String, VehicleDossier)] = []
        for (id, d) in dossiers {
            if let ended = d.endedAt {
                if now - ended > 30 { dossiers[id] = nil }
                continue
            }
            if let gallery = d.gallery { runOnDevice(trackID: id, d: d, gallery: gallery) }
            // Free tier: new cars wait for their turn and are served best view first.
            if quota.isFree, d.calls == 0, !isPriorityVehicle(id, d) {
                waiting.append((id, d))
            } else {
                considerQuery(trackID: id, d: d)
            }
        }
        waiting.sort { ($0.1.gallery?.shots.first?.score ?? 0) > ($1.1.gallery?.shots.first?.score ?? 0) }
        for (id, d) in waiting { considerQuery(trackID: id, d: d, ranked: true) }
    }

    // MARK: Badge OCR

    private func scheduleOCR(trackID: String, d: VehicleDossier, gallery: GallerySnapshot) {
        guard !d.ocrBusy, let best = gallery.shots.first else { return }
        let accurate: Bool
        switch d.ocrRuns {
        case 0:
            accurate = false
        case 1:
            accurate = true
        case 2, 3:
            // Only again when a clearly better crop arrived.
            guard best.score >= d.ocrScore * 1.3 else { return }
            accurate = true
        default:
            return
        }
        d.ocrBusy = true
        d.ocrScore = best.score
        let image = best.image
        Task.detached(priority: .utility) { [weak self] in
            let reading = BadgeOCR.read(image, accurate: accurate)
            await MainActor.run { self?.applyOCR(trackID: trackID, reading: reading) }
        }
    }

    private func applyOCR(trackID: String, reading: BadgeReading) {
        guard let d = dossiers[trackID] else { return }
        d.ocrBusy = false
        d.ocrRuns += 1
        for word in reading.words where !d.ocrWords.contains(word) { d.ocrWords.append(word) }
        if d.ocrWords.count > 8 { d.ocrWords.removeFirst(d.ocrWords.count - 8) }

        if let hit = reading.badge, d.badge == nil || hit.model != nil || d.badge?.model == nil {
            d.badge = hit
            d.evidence.removeAll { $0.source == .badge }
            d.evidence.append(.fromBadge(hit))
        }
        for number in reading.numbers
        where !d.evidence.contains(where: { $0.source == .modelNumber && $0.make == number.make && ModelCanon.agree($0.model, number.model) }) {
            d.evidence.append(.fromModelNumber(number))
            d.numberTexts.append(number.text)
        }
        refuse(trackID)
    }

    // MARK: On-device fallback

    private func runOnDevice(trackID: String, d: VehicleDossier, gallery: GallerySnapshot) {
        guard !d.onDeviceTried, OnDeviceVehicleID.isAvailable, let best = gallery.shots.first else { return }
        // Used when the cloud is not an option, and when the free tier is throttling: the car still gets an ID.
        let now = CACurrentMediaTime()
        let cloudOff = !online || VisionRouting.routes().allSatisfy { $0.key.isEmpty || quota.isThrottled($0.quotaKey, now: now) }
        let starved = quota.isFree && d.calls == 0 && now - d.created > 6
        guard cloudOff || starved else { return }
        d.onDeviceTried = true
        let image = best.image
        Task.detached(priority: .utility) { [weak self] in
            let guess = try? await OnDeviceVehicleID.identifyExterior(image)
            await MainActor.run { self?.applyOnDevice(trackID: trackID, guess: guess) }
        }
    }

    private func applyOnDevice(trackID: String, guess: HostGuess?) {
        guard let d = dossiers[trackID], let guess else { return }
        let make = BadgeTable.normalizeMake(IntelService.clean(guess.make))
        guard !make.isEmpty else { return }
        let canon = ModelCanon.canonical(make: make, model: IntelService.clean(guess.model))
        var e = VehicleEvidence(source: .onDevice, make: make, model: canon.model, confidence: min(max(guess.confidence ?? 0, 0), 1))
        let years = CarLabel.parseYears(IntelService.clean(guess.generation))
        if let start = years.0 { e.years = start...(years.1 ?? start) }
        d.evidence.removeAll { $0.source == .onDevice }
        d.evidence.append(e)
        refuse(trackID)
    }

    // MARK: Gemini policy

    private func isPriorityVehicle(_ trackID: String, _ d: VehicleDossier) -> Bool {
        lockedTrackID == trackID || watchHits[trackID] != nil || d.watchCandidate
    }

    /// Should an already-answered vehicle be asked again with the stronger model?
    private func wantsEscalation(_ d: VehicleDossier, priority: Bool) -> Bool {
        if priority { return true }
        guard d.geminiAnswers > 0 else { return false }
        if d.lastReported < 0.7 { return true }
        if d.fused.confirmed { return false }
        if let alt = d.fused.alternatives.first, alt.confidence >= 0.6 * max(d.fused.confidence, 0.01) { return true }
        if let top = d.gallery?.classifier.first, top.probability >= 0.4, !d.fused.make.isEmpty,
           top.label.make != d.fused.make || !ModelCanon.agree(top.label.model, d.fused.model) {
            return true
        }
        return false
    }

    /// Up to `count` crops, best first, preferring different viewpoints.
    private func pickShots(_ shots: [GalleryShot], count: Int) -> [GalleryShot] {
        var pool = shots
        var chosen: [GalleryShot] = []
        while chosen.count < count, !pool.isEmpty {
            func adjusted(_ s: GalleryShot) -> Float {
                s.score * (chosen.contains(where: { $0.bucket == s.bucket }) ? 0.6 : 1)
            }
            var index = 0
            for i in pool.indices where adjusted(pool[i]) > adjusted(pool[index]) { index = i }
            chosen.append(pool.remove(at: index))
        }
        return chosen
    }

    /// Starts at most one Gemini request for this vehicle when the policy says so:
    /// first pass with the fast model, then the strong model when unsure, disagreeing, locked or a watchlist candidate,
    /// and again when a clearly better view (1.5x the best score sent so far) arrives. At most 3 calls (4 for priority).
    /// On the free tier a car gets one first pass and one escalation (3 calls when locked or on the watchlist), two crops
    /// at reduced image resolution, and only while the day's budget allows it.
    func considerQuery(trackID: String, d: VehicleDossier, ranked: Bool = false) {
        guard online, !d.busy, d.endedAt == nil, let gallery = d.gallery, let best = gallery.shots.first else { return }
        let now = CACurrentMediaTime()
        let free = quota.isFree
        let locked = lockedTrackID == trackID
        let priority = isPriorityVehicle(trackID, d)
        let maxCalls = free ? (priority ? 3 : 2) : (priority ? Self.maxPriorityVehicleCalls : Self.maxVehicleCalls)
        guard d.calls < maxCalls, now >= netBlockedUntil else { return }
        if d.calls > 0, now - d.lastCallEnd < 1.2 { return }
        if free, d.calls == 0, !priority, !ranked { return }

        var chosen: VehicleTier?
        if d.calls == 0 {
            // Wait briefly for a decent first view instead of spending a call on a small, blurry crop.
            if best.score >= 0.18 || now - d.created > 1.5 { chosen = .lite }
        } else {
            let escalation = Settings.escalationEnabled && Settings.aiProvider == .gemini
            if escalation, d.strongCalls == 0, wantsEscalation(d, priority: priority) {
                // Wait a moment for a second view unless the vehicle matters.
                if gallery.shots.count >= 2 || priority || now - d.created > 2.5 { chosen = .strong }
            }
            if chosen == nil, !free || priority, best.score >= d.sentBestScore * 1.5, !d.fused.confirmed || priority {
                chosen = (d.lastTier == .strong || (escalation && d.lastReported < 0.7)) ? .strong : .lite
            }
        }
        guard let tier = chosen else { return }

        let kind: IntelKind = locked ? .locked : priority ? .watch : d.calls == 0 ? .firstPass : .escalation
        let routes = usableRoutes(kind: kind, strong: tier == .strong, now: now)
        guard let primary = routes.first else { return }
        if kind == .firstPass {
            guard quota.firstPassAvailable(now: now) else { return }
            quota.noteFirstPass(now: now)
        }

        let shots = pickShots(gallery.shots, count: free ? 2 : (tier == .lite ? 2 : 3))
        var context = VehicleQuery.Context()
        context.ocrLines = (d.badge.map { [$0.text] } ?? []) + d.ocrWords
        context.modelNumbers = d.numberTexts
        context.classifier = gallery.classifier
        context.colour = d.colour
        context.watch = Settings.watchlist
        let hinted = !gallery.classifier.isEmpty
        let thinking: String? = tier == .lite ? nil : (priority && d.strongCalls >= 1 ? "medium" : "low")
        let images = shots.map { $0.image }
        let watch = context.watch
        let answerID = d.nextAnswer
        var media: String?
        if free {
            if tier == .lite {
                media = (quota.fraction(primary.quotaKey) ?? 1) < 0.5 ? GeminiClient.lowRes : GeminiClient.mediumRes
            } else if !priority {
                media = GeminiClient.mediumRes
            }
        }

        d.nextAnswer += 1
        d.busy = true
        d.calls += 1
        if tier == .strong { d.strongCalls += 1 }
        d.lastTier = tier
        d.sentBestScore = best.score

        enqueue(Job(kind: kind, routes: routes, ttl: free ? 20 : 25, isStale: { [weak self] in
            // The track is gone, or the car was identified for certain while this waited.
            guard let d = self?.dossiers[trackID] else { return true }
            return d.endedAt != nil || (kind == .escalation && !priority && d.fused.confirmed)
        }, onStale: { [weak self] in
            // Never sent: give the call back.
            guard let d = self?.dossiers[trackID] else { return }
            d.busy = false
            d.calls = max(0, d.calls - 1)
            if tier == .strong { d.strongCalls = max(0, d.strongCalls - 1) }
        }, work: { [weak self] route in
            let answer = try await VehicleQuery.run(route: route, tier: tier, thinking: thinking,
                                                    images: images, context: context, media: media)
            await MainActor.run {
                self?.applyAnswer(trackID: trackID, answer: answer, tier: tier, provider: route.provider, hinted: hinted,
                                  answerID: answerID, watch: watch)
            }
        }, onFail: { [weak self] in
            guard let d = self?.dossiers[trackID] else { return }
            d.busy = false
            d.lastCallEnd = CACurrentMediaTime()
        }))
    }
    private func applyAnswer(trackID: String, answer: GeminiVehicleAnswer, tier: VehicleTier, provider: VisionProviderID,
                             hinted: Bool, answerID: Int, watch: [WatchItem]) {
        guard let d = dossiers[trackID] else { return }
        d.busy = false
        d.lastCallEnd = CACurrentMediaTime()
        d.geminiAnswers += 1
        d.lastReported = answer.reportedConfidence

        // Keep the last 3 answers per tier.
        let source = VehicleQuery.evidenceSource(tier: tier, provider: provider)
        let ids = Set(d.evidence.filter { $0.source == source }.map { $0.answer })
        if ids.count >= 3, let oldest = ids.min() { d.evidence.removeAll { $0.source == source && $0.answer == oldest } }
        d.evidence.append(contentsOf: VehicleQuery.evidence(from: answer, tier: tier, provider: provider, hinted: hinted, answerID: answerID))
        refuse(trackID)

        if let index = answer.watchlistMatch, index >= 0 { d.watchCandidate = true }
        if let index = answer.watchlistMatch, watch.indices.contains(index), answer.reportedConfidence >= 0.5 {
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
        } else if (answer.watchlistMatch ?? -1) < 0 {
            watchHits[trackID] = nil
        }
        refreshTarget()
    }

    // MARK: Fusion

    /// Re-runs the fusion over all evidence and publishes the result.
    func refuse(_ trackID: String) {
        guard let d = dossiers[trackID] else { return }
        let fused = VehicleIDFusion.fuse(d.evidence, geminiAnswers: d.geminiAnswers)
        d.fused = fused
        let intel = VehicleIntel(fused: fused, badge: d.badge?.text)
        if vehicles[trackID] != intel { vehicles[trackID] = intel }

        // Remember good IDs so the same car seen again inherits them.
        if fused.stage.rawValue >= VehicleStage.model.rawValue, fused.confidence >= 0.7,
           d.evidence.contains(where: { $0.source != .reid }), let print = d.print, d.storedSignature != fused.display {
            d.storedSignature = fused.display
            ReIDCache.shared.store(print, id: CachedVehicleID(
                make: fused.make, model: fused.model, generation: fused.generation, years: fused.years,
                trim: fused.trim, confidence: fused.confidence
            ))
        }
        if lockedTrackID == trackID || watchHits[trackID] != nil { refreshTarget() }
    }
}
