import Foundation
import CoreImage
import CoreVideo
import QuartzCore

final class VisionPipeline {
    var onSnapshot: ((PipelineSnapshot) -> Void)?

    var loadError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _loadError
    }
    private var _loadError: String?
    private var loadHandler: ((String?) -> Void)?

    var onLoadError: ((String?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return loadHandler
        }
        set {
            lock.lock()
            loadHandler = newValue
            let error = _loadError
            lock.unlock()
            if let error { newValue?(error) }
        }
    }

    var egoSpeed: (() -> Double?)?

    private let analysisQueue = DispatchQueue(label: "kestrel.analysis", qos: .userInteractive)
    private let loadQueue = DispatchQueue(label: "kestrel.modelload", qos: .utility)

    private let lock = NSLock()
    private var detector: Detector?
    private var choice: DetectorChoice
    private var requested: DetectorChoice
    private var fovDegrees: Double = 0
    private var pausesVehicleJobs = false
    private var thermal = ProcessInfo.processInfo.thermalState
    private var thermalSince = CACurrentMediaTime()

    private static let seriousGrace = 15.0
    private static let nightHz = 10

    private static func arMaxHz(thermal: ProcessInfo.ThermalState) -> Int {
        thermal == .nominal ? 45 : 30
    }

    private static let nightLitThreshold: Float = 0.12
    private static let nightDarkThreshold: Float = 0.08
    private var nightActive = false
    private var nightLit = true
    private var arActive = false
    private var scanActive = false
    private var pending = 0
    private var profile = Settings.perfProfile
    private var adaptive = AdaptiveRate(fps: Settings.perfProfile.cameraFPS)
    private var lastFrameTime: Double = 0
    private var inputInterval: Double = 1.0 / Double(Settings.perfProfile.cameraFPS)
    private var detCredit = 1.0
    private var frameCounter = 0
    private var bench: BenchRun?
    private var budget = DetectorBudget()

    private var failedChoice: DetectorChoice?

    let targetLock = TargetLock()

    private let tracker = Tracker()
    private let compensator = MotionCompensator()

    let gallery = CropGallery()
    private lazy var plateFinder = PlateFinder()
    private var ciContext: CIContext { Imaging.context }
    private var detTick = 0
    private var policy = DisplayPolicy.current
    private var lastGlobalCrop: Double = 0

    private static let colourWindow = 8
    private static let signalWindow = 5

    init() {
        MotionService.shared.start()
        Settings.migrateIfNeeded()
        let startProfile = Settings.perfProfile
        let wanted = startProfile.detector(thermal: ProcessInfo.processInfo.thermalState)
        choice = wanted
        requested = wanted

        loadQueue.async { [weak self] in
            let first = Detector(modelName: wanted.modelName)
            guard let self else { return }
            first.onFrame = { [weak self] result, buffer, time in
                self?.handle(result, buffer, time)
            }
            first.onError = { [weak self] message in self?.reportRunFailure(wanted, message) }
            self.lock.lock()
            self.detector = first
            self._loadError = first.loadError
            let handler = self.loadHandler
            self.lock.unlock()
            handler?(first.loadError)
        }

        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let state = ProcessInfo.processInfo.thermalState
            self.lock.lock()
            if state != self.thermal { self.thermalSince = CACurrentMediaTime() }
            self.thermal = state
            self.lock.unlock()
            self.refreshConfig()
            if state == .serious {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + VisionPipeline.seriousGrace + 0.5) {
                    self.refreshConfig()
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.refreshConfig()
        }
        refreshConfig()
    }

    var modelChoice: DetectorChoice {
        lock.lock()
        defer { lock.unlock() }
        return choice
    }

    func setSkipsVehicleJobs(_ value: Bool) {
        lock.lock()
        pausesVehicleJobs = value
        lock.unlock()
    }

    func setNightVision(_ active: Bool) {
        lock.lock()
        nightActive = active
        lock.unlock()
        refreshConfig()
    }

    func setARMode(_ active: Bool) {
        lock.lock()
        arActive = active
        detCredit = 1
        lock.unlock()
    }

    func setScanActive(_ active: Bool) {
        lock.lock()
        scanActive = active
        lock.unlock()
    }

    func setSceneLight(_ value: Float) {
        lock.lock()
        if value > Self.nightLitThreshold {
            nightLit = true
        } else if value < Self.nightDarkThreshold {
            nightLit = false
        }
        lock.unlock()
    }

    var nightStatus: String? {
        lock.lock()
        defer { lock.unlock() }
        guard nightActive else { return nil }
        return nightLit ? "DET \(choice.letter) NIGHT \(Self.nightHz)HZ" : "DET PAUSED DARK"
    }

    private var skipsVehicleJobs: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pausesVehicleJobs
    }

    func setFieldOfView(_ degrees: Double) {
        lock.lock()
        fovDegrees = degrees
        lock.unlock()
    }

    func process(_ buffer: CVPixelBuffer, captureTime: Double = 0) {
        lock.lock()
        frameCounter += 1
        let det = detector
        let state = effectiveThermal()
        let halved = adaptive.halved
        let current = profile
        let benchRun = bench
        let now = CACurrentMediaTime()
        if lastFrameTime > 0, now - lastFrameTime < 0.5 {
            inputInterval += (now - lastFrameTime - inputInterval) * 0.05
        }
        lastFrameTime = now

        let night = nightActive
        let nightPaused = night && !nightLit
        let profileHz = current.detectHz(thermal: state, adaptiveHalved: halved)
        let hz = night ? Self.nightHz : (arActive ? min(profileHz, Self.arMaxHz(thermal: state)) : profileHz)
        let cameraHz = inputInterval > 0 ? min(Double(current.cameraFPS), 1 / inputInterval) : Double(current.cameraFPS)
        detCredit = min(detCredit + Double(hz) / max(cameraHz, 1), 2)
        var runDetector = false
        if detCredit >= 1 {
            detCredit -= 1
            runDetector = !nightPaused && !scanActive
        }
        lock.unlock()

        let scheduler = ANEScheduler.shared
        scheduler.setPeriod(1 / Double(hz))
        scheduler.setLockActive(targetLock.isActive)

        targetLock.frameStride = current.isHot(state) ? 2 : 1
        targetLock.process(buffer, time: now, captureTime: captureTime)

        if let benchRun {
            benchRun.feed(buffer, captureTime: captureTime)
            return
        }
        guard let det, runDetector else { return }
        det.process(buffer, time: CACurrentMediaTime(), captureTime: captureTime)
    }

    private func effectiveThermal() -> ProcessInfo.ThermalState {
        if thermal == .serious, CACurrentMediaTime() - thermalSince < Self.seriousGrace { return .fair }
        return thermal
    }

    var measuredCameraFPS: Double {
        lock.lock()
        defer { lock.unlock() }
        return inputInterval > 0 ? 1 / inputInterval : 0
    }

    func runBenchmark(_ choice: DetectorChoice, seconds: Double, completion: @escaping (BenchStats?) -> Void) {
        loadQueue.async { [weak self] in
            let detector = Detector(modelName: choice.modelName)
            guard let self, detector.loadError == nil else {
                completion(nil)
                return
            }
            let run = BenchRun(detector: detector, seconds: seconds) { [weak self] stats in
                self?.lock.lock()
                self?.bench = nil
                self?.lock.unlock()
                completion(stats)
            }
            self.lock.lock()
            self.bench = run
            self.lock.unlock()

            self.loadQueue.asyncAfter(deadline: .now() + seconds + 10) { run.abort() }
        }
    }

    private func refreshConfig() {
        let wantedProfile = Settings.perfProfile
        lock.lock()
        if wantedProfile != profile {
            profile = wantedProfile
            adaptive = AdaptiveRate(fps: wantedProfile.cameraFPS)
            inputInterval = 1.0 / Double(wantedProfile.cameraFPS)
            detCredit = 1
            failedChoice = nil
            budget.reset()
        }
        let state = thermal
        let effective = effectiveThermal()
        lock.unlock()

        gallery.setMinAddInterval(wantedProfile.galleryMinAdd)
        targetLock.setAllowsFast(!wantedProfile.lockAlwaysAccurate || wantedProfile.isHot(effective))
        ANEScheduler.shared.setClassifierLimit(wantedProfile.classifierPerWindow)
        ANEScheduler.shared.setThermal(state)
        reloadModelIfNeeded()
    }

    private func reloadModelIfNeeded() {
        lock.lock()
        let wanted = nightActive ? DetectorChoice.s : profile.detector(thermal: thermal)
        if wanted == choice || wanted == requested || wanted == failedChoice {
            lock.unlock()
            return
        }
        requested = wanted
        lock.unlock()

        loadQueue.async { [weak self] in
            let fresh = Detector(modelName: wanted.modelName)
            guard let self else { return }
            self.lock.lock()
            var installed = false
            var failure: String?
            if fresh.loadError == nil && self.requested == wanted {
                fresh.onFrame = { [weak self] result, buffer, time in
                    self?.handle(result, buffer, time)
                }
                fresh.onError = { [weak self] message in self?.reportRunFailure(wanted, message) }
                self.detector?.onFrame = nil
                self.detector = fresh
                self.choice = wanted
                self.failedChoice = nil
                self._loadError = nil
                installed = true
            } else {

                if fresh.loadError != nil {
                    failure = "Could not switch to \(wanted.title): \(fresh.loadError ?? "")"
                    self.failedChoice = wanted
                    self._loadError = failure
                }
                self.requested = self.choice
            }
            let handler = self.loadHandler
            self.lock.unlock()
            if installed { handler?(nil) }
            if let failure { handler?(failure) }
        }
    }

    private func reportRunFailure(_ model: DetectorChoice, _ message: String) {
        let text = "Detection model \(model.title) failed: \(message)"
        lock.lock()
        failedChoice = model
        _loadError = text
        let handler = loadHandler
        lock.unlock()
        handler?(text)
    }

    private func handle(_ result: DetectionResult, _ buffer: CVPixelBuffer, _ time: Double) {
        lock.lock()

        adaptive.record(ms: result.inferenceMs, at: CACurrentMediaTime(),
                        eligible: profile != .maximum && profile != .ultra && inputInterval < 1.0 / (Double(profile.cameraFPS) * 0.75))
        let reduced = adaptive.halved
        if profile == .ultra {
            budget.record(ms: result.inferenceMs, at: CACurrentMediaTime())
        }
        if pending >= 2 {
            lock.unlock()
            return
        }
        pending += 1
        let fov = fovDegrees
        let thermalState = effectiveThermal()
        let frameIndex = frameCounter
        let current = profile
        let active = choice
        lock.unlock()

        analysisQueue.async { [self] in
            defer {
                lock.lock()
                pending -= 1
                lock.unlock()
            }
            analyse(result, buffer, time, fov: fov, thermal: thermalState, frameIndex: frameIndex, reduced: reduced,
                    profile: current, model: active)
        }
    }

    private func analyse(_ result: DetectionResult, _ buffer: CVPixelBuffer, _ time: Double,
                         fov: Double, thermal: ProcessInfo.ThermalState, frameIndex: Int, reduced: Bool,
                         profile: PerfProfile, model: DetectorChoice) {
        detTick += 1
        let stats = PerfStats.shared
        let frameSize = result.frameSize
        let focal = Ranging.focalPixels(fovDegrees: fov, frameSize: frameSize)

        let pts = result.captureTime > 0 ? result.captureTime : time
        let motionToken = stats.begin(.motion)
        let motion = compensator.update(
            buffer: buffer, pts: pts, frameSize: frameSize, focal: focal,
            allowVisual: thermal.rawValue < ProcessInfo.ThermalState.serious.rawValue || detTick % 2 == 0)
        stats.end(motionToken)
        let trackerToken = stats.begin(.tracker)
        policy = DisplayPolicy.current
        tracker.policy = policy
        tracker.update(result.detections, time: time, pts: pts, motion: motion, egoSpeed: egoSpeed?())
        stats.end(trackerToken)

        for s in tracker.states {
            s.track.plates.removeAll { time - $0.lastSeen > 0.7 }
        }

        for job in tracker.nextPrintRequests(max: profile.printsPerFrame, time: time) {
            let accepted = FeaturePrintService.shared.submit(
                buffer: buffer, rect: job.rect,
                dropped: { [weak self] in
                    self?.analysisQueue.async { self?.tracker.cancelPrint(id: job.id) }
                },
                completion: { [weak self] observation in
                    self?.analysisQueue.async {
                        self?.tracker.receivePrint(id: job.id, observation: observation, time: CACurrentMediaTime())
                    }
                }
            )
            if !accepted { tracker.cancelPrint(id: job.id) }
        }

        if detTick % 60 == 0 { gallery.prune(keeping: Set(tracker.states.map { $0.track.id })) }

        let plateReady = plateFinder.isAvailable
        _ = PixelAnalysis.withPixels(buffer) { view in
            for s in tracker.states where s.confirmed && s.track.misses == 0 {
                analyseTrack(s, view: view, buffer: buffer, time: time, frameSize: frameSize,
                             focal: focal, plateReady: plateReady, profile: profile)
            }
        }

        targetLock.fuse(tracks: tracker.confirmedTracks, detections: result.detections, time: time)

        lock.lock()
        let capped = arActive
        lock.unlock()
        let profileHz = profile.detectHz(thermal: thermal, adaptiveHalved: reduced)
        let hz = capped ? min(profileHz, Self.arMaxHz(thermal: thermal)) : profileHz
        var mode = "DET \(model.letter) \(hz)HZ"
        if let night = nightStatus {
            mode = night
        } else if profile.isHot(thermal) {
            mode += " THERMAL"
        } else if reduced {
            mode += " ADAPTIVE"
        }
        var snapshot = PipelineSnapshot(
            detections: result.detections,
            tracks: tracker.confirmedTracks.filter { $0.displayable },
            totals: tracker.totals,
            frameSize: frameSize,
            inferenceMs: result.inferenceMs,
            frameIndex: frameIndex,
            mode: mode,
            plateStatus: plateFinder.formatProblem ?? plateFinder.loadError
        )
        lock.lock()
        snapshot.rateNotice = profile == .ultra ? budget.notice : nil
        lock.unlock()
        var info = tracker.info
        let centre = motion.map(CGPoint(x: 0.5, y: 0.5))
        info.cmcDX = (Double(centre.x) - 0.5) * Double(frameSize.width)
        info.cmcDY = (Double(centre.y) - 0.5) * Double(frameSize.height)
        info.cmcScale = motion.scale
        info.gyroOK = motion.gyroOK
        info.visualOK = motion.visualOK
        info.gyroGain = compensator.gyroGain
        info.visualMs = compensator.visualMs
        snapshot.tracker = info
        if UserDefaults.standard.bool(forKey: SettingsKey.trackerDebug) {
            snapshot.debugTracks = tracker.allTracks.filter { $0.lifecycle != .confirmed || !$0.displayable }
        }
        onSnapshot?(snapshot)

        schedulePlates(buffer, time: time, frameSize: frameSize, thermal: thermal, profile: profile)
    }

    private func analyseTrack(_ s: TrackState, view: PixelView, buffer: CVPixelBuffer, time: Double,
                              frameSize: CGSize, focal: Double?, plateReady: Bool, profile: PerfProfile) {
        s.ticks += 1
        let rect = s.track.rect
        let heightPx = rect.height * frameSize.height
        let widthPx = rect.width * frameSize.width

        switch s.track.category {
        case .veh where !skipsVehicleJobs:
            if (s.ticks - 1) % profile.colourEvery == 0 {
                if heightPx >= 24, let colour = PixelAnalysis.vehicleColour(view, rect: rect),
                   let idx = VehicleColour.allCases.firstIndex(of: colour) {
                    s.colourVotes.append(idx)
                    if s.colourVotes.count > VisionPipeline.colourWindow { s.colourVotes.removeFirst() }
                    var counts = [Int](repeating: 0, count: VehicleColour.allCases.count)
                    for v in s.colourVotes { counts[v] += 1 }
                    if let best = counts.indices.max(by: { counts[$0] < counts[$1] }) {

                        if !policy.strict || DisplayPolicy.decisive(best: counts[best], total: s.colourVotes.count, minVotes: 3) {
                            s.track.colour = VehicleColour.allCases[best]
                        } else {
                            s.track.colour = nil
                        }
                    }
                }
                updateBestCrop(s, view: view, buffer: buffer, time: time, frameSize: frameSize,
                               widthPx: widthPx, heightPx: heightPx, plateReady: plateReady)
                gallery.consider(trackID: s.track.id, rect: rect, time: time, view: view, buffer: buffer)
            }
        case .sig:
            if s.ticks % 2 == 1 && heightPx >= 8 {
                s.signalVotes.append(PixelAnalysis.signalState(view, rect: rect))
                if s.signalVotes.count > VisionPipeline.signalWindow { s.signalVotes.removeFirst() }
                var counts: [SignalState: Int] = [:]
                for v in s.signalVotes where v != .unknown { counts[v, default: 0] += 1 }
                let best = counts.max(by: { $0.value < $1.value })
                if let best, policy.strict,
                   !DisplayPolicy.decisive(best: best.value, total: counts.values.reduce(0, +), minVotes: 2) {
                    s.track.signal = .unknown
                } else {
                    s.track.signal = best?.key ?? .unknown
                }
            }
        default:
            break
        }

        if let focal, let r = Ranging.range(for: s.track, focal: focal, frameSize: frameSize) {
            Ranging.update(s, rawRange: r, time: time)
        } else {

            s.track.rangeStable = false
        }

        if s.track.category == .veh {
            StatusEstimator.update(s, time: time, frameSize: frameSize, egoSpeed: egoSpeed?())
        }
    }

    private func updateBestCrop(_ s: TrackState, view: PixelView, buffer: CVPixelBuffer, time: Double,
                                frameSize: CGSize, widthPx: CGFloat, heightPx: CGFloat, plateReady: Bool) {
        let rect = s.track.rect
        let edge: CGFloat = 0.01
        guard widthPx >= 90, heightPx >= 90,
              rect.minX > edge, rect.minY > edge, rect.maxX < 1 - edge, rect.maxY < 1 - edge else { return }
        let mask = Settings.maskPlates

        guard !(mask && plateReady) || s.track.plateChecks >= 2 else { return }
        guard time - s.lastCropRender >= 0.8, time - lastGlobalCrop >= 0.08 else { return }

        let sharp = PixelAnalysis.sharpness(view, rect: rect)
        let score = Float(rect.width * rect.height) * (sharp + 0.02) * 1000
        let best = s.track.bestCrop
        let needsMask = mask && best != nil && best?.plateMasked == false && !s.knownPlateRels.isEmpty
        let better = best == nil || score > (best?.score ?? 0) * 1.2
        guard better || needsMask else { return }

        let plateRels = mask ? s.knownPlateRels : []
        guard let image = renderCrop(buffer, rect: rect, plateRels: plateRels) else { return }
        s.lastCropRender = time
        lastGlobalCrop = time
        s.track.bestCrop = BestCrop(
            time: time, rect: rect, score: score, image: image,
            plateMasked: !plateRels.isEmpty, version: (best?.version ?? 0) + 1
        )
    }

    private func renderCrop(_ buffer: CVPixelBuffer, rect: CGRect, plateRels: [CGRect]) -> CGImage? {
        let W = CGFloat(CVPixelBufferGetWidth(buffer))
        let H = CGFloat(CVPixelBufferGetHeight(buffer))
        let padded = rect.insetBy(dx: -rect.width * 0.04, dy: -rect.height * 0.04)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        let crop = CGRect(x: padded.minX * W, y: (1 - padded.maxY) * H, width: padded.width * W, height: padded.height * H).integral
        guard crop.width >= 8, crop.height >= 8 else { return nil }

        var image = CIImage(cvPixelBuffer: buffer)
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))

        for rel in plateRels {
            let grow = 0.15
            let p = CGRect(
                x: rect.minX + rel.minX * rect.width,
                y: rect.minY + rel.minY * rect.height,
                width: rel.width * rect.width,
                height: rel.height * rect.height
            ).insetBy(dx: -rel.width * rect.width * grow, dy: -rel.height * rect.height * grow)
            let mask = CGRect(
                x: p.minX * W - crop.minX,
                y: (1 - p.maxY) * H - crop.minY,
                width: p.width * W,
                height: p.height * H
            )
            image = CIImage(color: .black).cropped(to: mask).composited(over: image)
        }

        let scale = min(1, 384 / max(crop.width, crop.height))
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let out = CGRect(x: 0, y: 0, width: floor(crop.width * scale), height: floor(crop.height * scale))
        return ciContext.createCGImage(image, from: out)
    }

    private func schedulePlates(_ buffer: CVPixelBuffer, time: Double, frameSize: CGSize,
                                thermal: ProcessInfo.ThermalState, profile: PerfProfile) {
        guard !skipsVehicleJobs, let plan = profile.platePlan(thermal: thermal), detTick % plan.every == 0, plateFinder.isAvailable else { return }

        let candidates = tracker.states
            .filter { $0.confirmed && $0.track.category == .veh && $0.track.misses == 0
                && $0.track.rect.height * frameSize.height >= 50 }
            .sorted { $0.track.rect.width * $0.track.rect.height > $1.track.rect.width * $1.track.rect.height }
            .prefix(plan.count)

        let maxAge = min(max(2.0 * Double(plan.every) / Double(profile.detectHz(thermal: thermal, adaptiveHalved: false)), 0.06), 0.25)
        for s in candidates {
            let v = s.track.rect
            ANEScheduler.shared.submit(.plates, maxAge: maxAge, work: { [self] in
                let found = plateFinder.detect(in: buffer, vehicle: v)
                analysisQueue.async { [self] in applyPlate(s, found: found, vehicle: v, time: time) }
            })
        }
    }

    private func applyPlate(_ s: TrackState, found: (rect: CGRect, confidence: Float)?, vehicle v: CGRect, time: Double) {
        s.track.plateChecks += 1
        guard let (plate, conf) = found, v.width > 0, v.height > 0 else { return }

        var rel = CGRect(
            x: (plate.minX - v.minX) / v.width,
            y: (plate.minY - v.minY) / v.height,
            width: plate.width / v.width,
            height: plate.height / v.height
        )
        if let old = s.track.plates.first, Tracker.iou(old.relRect, rel) > 0.3 {
            rel = CGRect(
                x: old.relRect.minX * 0.5 + rel.minX * 0.5,
                y: old.relRect.minY * 0.5 + rel.minY * 0.5,
                width: old.relRect.width * 0.5 + rel.width * 0.5,
                height: old.relRect.height * 0.5 + rel.height * 0.5
            )
        }
        s.track.plates = [PlateBox(relRect: rel, confidence: conf, lastSeen: time)]

        if let idx = s.knownPlateRels.firstIndex(where: { Tracker.iou($0, rel) > 0.3 }) {
            s.knownPlateRels[idx] = rel
        } else {
            s.knownPlateRels.append(rel)
            if s.knownPlateRels.count > 3 { s.knownPlateRels.removeFirst() }

            if Settings.maskPlates, s.track.bestCrop?.plateMasked == false {
                s.track.bestCrop?.image = nil
                s.track.bestCrop?.version += 1
            }
        }

        s.plateHits += 1
        if s.plateHits >= 2 && !s.plateCounted {
            s.plateCounted = true
            tracker.countPlate()
        }
    }
}
