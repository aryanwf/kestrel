import Foundation
import CoreImage
import CoreVideo
import QuartzCore

/// Owns the detector(s), tracker and pixel analysis.
///
/// Threads: `process` runs on the camera frame queue, `Detector` on its own queue, and everything after
/// detection (tracking, colour, range, plates, crops) on one serial analysis queue. Snapshots are delivered
/// on the analysis queue; the receiver must hop to the main thread.
final class VisionPipeline {
    var onSnapshot: ((PipelineSnapshot) -> Void)?
    /// Error from loading the object detector, if any. The model loads in the background after launch.
    var loadError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _loadError
    }
    private var _loadError: String?
    private var loadHandler: ((String?) -> Void)?

    /// Called (on any thread) when a model load finishes: with the error, or nil when it worked. Also called right
    /// away if an error is already known.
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
    /// Our own speed in m/s (nil when unknown). Called on the analysis queue, so it must be thread-safe.
    /// Set before the camera starts.
    var egoSpeed: (() -> Double?)?

    private let analysisQueue = DispatchQueue(label: "kestrel.analysis", qos: .userInteractive)
    private let loadQueue = DispatchQueue(label: "kestrel.modelload", qos: .utility)

    // Shared state, guarded by `lock`.
    private let lock = NSLock()
    private var detector: Detector?
    private var choice: DetectorChoice
    private var requested: DetectorChoice
    private var fovDegrees: Double = 0
    private var thermal = ProcessInfo.processInfo.thermalState
    private var thermalSince = CACurrentMediaTime()

    /// `.serious` first only pauses the classifier and reranker (the scheduler sees it at once). The pipeline treats
    /// it as hot (30 Hz detection, plates throttled, cheaper lock) after this many seconds of it. `.fair` never counts.
    private static let seriousGrace = 15.0
    private var pending = 0
    private var profile = Settings.perfProfile
    private var adaptive = AdaptiveRate(fps: Settings.perfProfile.cameraFPS)
    private var lastFrameTime: Double = 0
    private var inputInterval: Double = 1.0 / Double(Settings.perfProfile.cameraFPS)
    private var detCredit = 1.0
    private var frameCounter = 0
    private var bench: BenchRun?
    /// A model that failed to load or run. Not tried again until the profile or its model setting changes.
    private var failedChoice: DetectorChoice?

    /// Single-target lock. Runs on every camera frame, independent of the detector rate.
    let targetLock = TargetLock()

    // Analysis queue only.
    private let tracker = Tracker()
    private let compensator = MotionCompensator()
    /// Multi-view crops per vehicle track for vehicle ID. Thread-safe; read it from any thread.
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

        // Loading a Core ML model can take seconds the first time (Neural Engine compile). Keep it off the main thread.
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

    // MARK: Public API

    /// Which object detector is active. It follows the performance profile and the thermal state.
    var modelChoice: DetectorChoice {
        lock.lock()
        defer { lock.unlock() }
        return choice
    }

    /// Horizontal field of view of the active camera format, in degrees.
    func setFieldOfView(_ degrees: Double) {
        lock.lock()
        fovDegrees = degrees
        lock.unlock()
    }

    /// Call for every camera frame (frame queue).
    /// `captureTime` is the frame's presentation timestamp (camera clock = CACurrentMediaTime clock); 0 if unknown.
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

        // Detector rate: a credit accumulates by (detector Hz / camera Hz) per frame and a pass costs one. For 45 Hz
        // from a 60 fps camera that runs 3 of 4 frames; for 30 Hz from 45 fps, 2 of 3.
        let hz = current.detectHz(thermal: state, adaptiveHalved: halved)
        let cameraHz = inputInterval > 0 ? min(Double(current.cameraFPS), 1 / inputInterval) : Double(current.cameraFPS)
        detCredit = min(detCredit + Double(hz) / max(cameraHz, 1), 2)
        var runDetector = false
        if detCredit >= 1 {
            detCredit -= 1
            runDetector = true
        }
        lock.unlock()

        let scheduler = ANEScheduler.shared
        scheduler.setPeriod(1 / Double(hz))
        scheduler.setLockActive(targetLock.isActive)

        // The lock follows its target on every camera frame, even when the detector runs at a lower rate.
        targetLock.frameStride = current.isHot(state) ? 2 : 1
        targetLock.process(buffer, time: now, captureTime: captureTime)

        if let benchRun {
            benchRun.feed(buffer, captureTime: captureTime)
            return
        }
        guard let det, runDetector else { return }
        det.process(buffer, time: CACurrentMediaTime(), captureTime: captureTime)
    }

    /// Lock held. The thermal state the pipeline reacts to (see `seriousGrace`).
    private func effectiveThermal() -> ProcessInfo.ThermalState {
        if thermal == .serious, CACurrentMediaTime() - thermalSince < Self.seriousGrace { return .fair }
        return thermal
    }

    // MARK: Benchmark

    /// Camera frames per second measured on the frame queue.
    var measuredCameraFPS: Double {
        lock.lock()
        defer { lock.unlock() }
        return inputInterval > 0 ? 1 / inputInterval : 0
    }

    /// Loads `choice` and runs it on live frames for `seconds` (after a short warm-up). The normal detector idles
    /// meanwhile. `completion` gets nil when the model does not load or no frames arrive.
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
            // No frames (camera stopped or app in the background): give up.
            self.loadQueue.asyncAfter(deadline: .now() + seconds + 10) { run.abort() }
        }
    }

    // MARK: Profile and model switching

    /// Reads the profile and thermal state, passes the settings that depend on them to the parts that need them
    /// and swaps the detector if another one is wanted. Called on every defaults change and thermal change.
    private func refreshConfig() {
        let wantedProfile = Settings.perfProfile
        lock.lock()
        if wantedProfile != profile {
            profile = wantedProfile
            adaptive = AdaptiveRate(fps: wantedProfile.cameraFPS)
            inputInterval = 1.0 / Double(wantedProfile.cameraFPS)
            detCredit = 1
            failedChoice = nil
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
        let wanted = profile.detector(thermal: thermal)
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
                // Keep the old detector running, but say so: the settings picker already shows the new choice.
                if fresh.loadError != nil {
                    failure = "MODEL SWITCH FAILED // \(wanted.title) // \(fresh.loadError ?? "")"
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

    /// The loaded model throws on every frame. Detector queue.
    private func reportRunFailure(_ model: DetectorChoice, _ message: String) {
        let text = "MODEL RUN FAILED // \(model.title) // \(message)"
        lock.lock()
        failedChoice = model
        _loadError = text
        let handler = loadHandler
        lock.unlock()
        handler?(text)
    }

    // MARK: Frame handling

    private func handle(_ result: DetectionResult, _ buffer: CVPixelBuffer, _ time: Double) {
        lock.lock()
        // inputInterval is measured on every camera frame, including ones skipped before the detector.
        adaptive.record(ms: result.inferenceMs, at: CACurrentMediaTime(),
                        eligible: profile != .maximum && inputInterval < 1.0 / (Double(profile.cameraFPS) * 0.75))
        let reduced = adaptive.halved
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
        // Camera motion since the previous analysed frame: gyro rotation + image registration.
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

        // Appearance embeddings for re-identification. They run on the ANE scheduler at the lowest priority, so
        // a crop that does not fit before the next detector pass waits, and is dropped when it gets too old.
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

        let hz = profile.detectHz(thermal: thermal, adaptiveHalved: reduced)
        var mode = "DET \(model.letter) \(hz)HZ"
        if profile.isHot(thermal) {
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

    // MARK: Per-track analysis

    private func analyseTrack(_ s: TrackState, view: PixelView, buffer: CVPixelBuffer, time: Double,
                              frameSize: CGSize, focal: Double?, plateReady: Bool, profile: PerfProfile) {
        s.ticks += 1
        let rect = s.track.rect
        let heightPx = rect.height * frameSize.height
        let widthPx = rect.width * frameSize.width

        switch s.track.category {
        case .veh:
            if (s.ticks - 1) % profile.colourEvery == 0 {
                if heightPx >= 24, let colour = PixelAnalysis.vehicleColour(view, rect: rect),
                   let idx = VehicleColour.allCases.firstIndex(of: colour) {
                    s.colourVotes.append(idx)
                    if s.colourVotes.count > VisionPipeline.colourWindow { s.colourVotes.removeFirst() }
                    var counts = [Int](repeating: 0, count: VehicleColour.allCases.count)
                    for v in s.colourVotes { counts[v] += 1 }
                    if let best = counts.indices.max(by: { counts[$0] < counts[$1] }) {
                        // Strict mode names a colour only when most recent samples agree.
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
            // Clipped by the frame edge or implausible.
            s.track.rangeStable = false
        }

        if s.track.category == .veh {
            StatusEstimator.update(s, time: time, frameSize: frameSize, egoSpeed: egoSpeed?())
        }
    }

    // MARK: Best crop

    private func updateBestCrop(_ s: TrackState, view: PixelView, buffer: CVPixelBuffer, time: Double,
                                frameSize: CGSize, widthPx: CGFloat, heightPx: CGFloat, plateReady: Bool) {
        let rect = s.track.rect
        let edge: CGFloat = 0.01
        guard widthPx >= 90, heightPx >= 90,
              rect.minX > edge, rect.minY > edge, rect.maxX < 1 - edge, rect.maxY < 1 - edge else { return }
        let mask = Settings.maskPlates
        // With masking on, wait until the plate detector has had a couple of looks.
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
        // Core Image uses a bottom-left origin.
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

    // MARK: Plates

    /// Queues the plate detector for the nearest vehicles (the profile sets how many and how often). Each vehicle is
    /// its own scheduler job, so what does not fit before the next detector pass waits or is dropped.
    private func schedulePlates(_ buffer: CVPixelBuffer, time: Double, frameSize: CGSize,
                                thermal: ProcessInfo.ThermalState, profile: PerfProfile) {
        guard let plan = profile.platePlan(thermal: thermal), detTick % plan.every == 0, plateFinder.isAvailable else { return }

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

    /// Analysis queue. Stores a plate result found by a scheduler job; `vehicle` is the box the job searched in.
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
            // Masking on: a crop made before this plate was known still shows it. Drop it until it is redrawn.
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
