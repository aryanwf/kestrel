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
    private var pending = 0
    private var adaptive = AdaptiveRate()
    private var lastFrameTime: Double = 0
    private var inputInterval: Double = 1.0 / 60
    private var frameCounter = 0

    /// Single-target lock. Runs on every camera frame, independent of the detector rate.
    let targetLock = TargetLock()

    // Analysis queue only.
    private let tracker = Tracker()
    private let compensator = MotionCompensator()
    /// Multi-view crops per vehicle track for vehicle ID. Thread-safe; read it from any thread.
    let gallery = CropGallery()
    private lazy var plateFinder = PlateFinder()
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])
    private var detTick = 0
    private var lastGlobalCrop: Double = 0

    private static let colourEvery = 6
    private static let colourWindow = 8
    private static let signalWindow = 5

    init() {
        MotionService.shared.start()
        let wanted = VisionPipeline.storedChoice()
        choice = wanted
        requested = wanted

        // Loading a Core ML model can take seconds the first time (Neural Engine compile). Keep it off the main thread.
        loadQueue.async { [weak self] in
            let first = Detector(modelName: wanted.modelName)
            guard let self else { return }
            first.onFrame = { [weak self] result, buffer, time in
                self?.handle(result, buffer, time)
            }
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
            self.thermal = state
            self.lock.unlock()
        }
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.reloadModelIfNeeded()
        }
    }

    // MARK: Public API

    /// Which object detector is active. Setting it writes UserDefaults `detectorModel` and swaps the model in the background.
    var modelChoice: DetectorChoice {
        get {
            lock.lock()
            defer { lock.unlock() }
            return choice
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: DetectorChoice.defaultsKey)
            reloadModelIfNeeded()
        }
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
        let n = frameCounter
        let det = detector
        let state = thermal
        let halved = adaptive.halved
        let now = CACurrentMediaTime()
        if lastFrameTime > 0, now - lastFrameTime < 0.5 {
            inputInterval += (now - lastFrameTime - inputInterval) * 0.05
        }
        lastFrameTime = now
        lock.unlock()

        // The lock follows its target on every camera frame, even when the detector runs at 30 Hz or skips frames.
        targetLock.frameStride = state.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? 2 : 1
        targetLock.process(buffer, time: now, captureTime: captureTime)

        guard let det else { return }
        if (state.rawValue >= ProcessInfo.ThermalState.serious.rawValue || halved) && n % 2 == 1 { return }
        det.process(buffer, time: CACurrentMediaTime(), captureTime: captureTime)
    }

    // MARK: Model switching

    private static func storedChoice() -> DetectorChoice {
        DetectorChoice(rawValue: UserDefaults.standard.string(forKey: DetectorChoice.defaultsKey) ?? "n") ?? .n
    }

    private func reloadModelIfNeeded() {
        let wanted = VisionPipeline.storedChoice()
        lock.lock()
        if wanted == choice || wanted == requested {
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
            if fresh.loadError == nil && self.requested == wanted {
                fresh.onFrame = { [weak self] result, buffer, time in
                    self?.handle(result, buffer, time)
                }
                self.detector?.onFrame = nil
                self.detector = fresh
                self.choice = wanted
                self._loadError = nil
                installed = true
            } else {
                self.requested = self.choice
            }
            let handler = self.loadHandler
            self.lock.unlock()
            if installed { handler?(nil) }
        }
    }

    // MARK: Frame handling

    private func handle(_ result: DetectionResult, _ buffer: CVPixelBuffer, _ time: Double) {
        lock.lock()
        // inputInterval is measured on every camera frame, including ones skipped before the detector.
        adaptive.record(ms: result.inferenceMs, at: CACurrentMediaTime(), eligible: inputInterval < 1.0 / 45)
        let halved = adaptive.halved
        if pending >= 2 {
            lock.unlock()
            return
        }
        pending += 1
        let fov = fovDegrees
        let thermalState = thermal
        let frameIndex = frameCounter
        lock.unlock()

        analysisQueue.async { [self] in
            defer {
                lock.lock()
                pending -= 1
                lock.unlock()
            }
            analyse(result, buffer, time, fov: fov, thermal: thermalState, frameIndex: frameIndex, adaptive: halved)
        }
    }

    private func analyse(_ result: DetectionResult, _ buffer: CVPixelBuffer, _ time: Double,
                         fov: Double, thermal: ProcessInfo.ThermalState, frameIndex: Int, adaptive: Bool) {
        detTick += 1
        let frameSize = result.frameSize
        let focal = Ranging.focalPixels(fovDegrees: fov, frameSize: frameSize)
        // Camera motion since the previous analysed frame: gyro rotation + image registration.
        let pts = result.captureTime > 0 ? result.captureTime : time
        let motion = compensator.update(
            buffer: buffer, pts: pts, frameSize: frameSize, focal: focal,
            allowVisual: thermal.rawValue < ProcessInfo.ThermalState.serious.rawValue || detTick % 2 == 0)
        tracker.update(result.detections, time: time, pts: pts, motion: motion, egoSpeed: egoSpeed?())

        for s in tracker.states {
            s.track.plates.removeAll { time - $0.lastSeen > 0.7 }
        }

        // Appearance embeddings for re-identification: at most two crops per frame, one batch in flight.
        for job in tracker.nextPrintRequests(max: 2, time: time) {
            let accepted = FeaturePrintService.shared.submit(buffer: buffer, rect: job.rect) { [weak self] observation in
                self?.analysisQueue.async {
                    self?.tracker.receivePrint(id: job.id, observation: observation, time: CACurrentMediaTime())
                }
            }
            if !accepted { tracker.cancelPrint(id: job.id) }
        }

        if detTick % 60 == 0 { gallery.prune(keeping: Set(tracker.states.map { $0.track.id })) }

        let plateReady = plateFinder.isAvailable
        _ = PixelAnalysis.withPixels(buffer) { view in
            for s in tracker.states where s.confirmed && s.track.misses == 0 {
                analyseTrack(s, view: view, buffer: buffer, time: time, frameSize: frameSize,
                             focal: focal, plateReady: plateReady)
            }
        }

        targetLock.fuse(tracks: tracker.confirmedTracks, detections: result.detections, time: time)

        let degraded = thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        var snapshot = PipelineSnapshot(
            detections: result.detections,
            tracks: tracker.confirmedTracks,
            totals: tracker.totals,
            frameSize: frameSize,
            inferenceMs: result.inferenceMs,
            frameIndex: frameIndex,
            mode: degraded ? "DET 30HZ THERMAL" : (adaptive ? "DET 30HZ ADAPTIVE" : "DET 60HZ"),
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
            snapshot.debugTracks = tracker.allTracks.filter { $0.lifecycle != .confirmed }
        }
        onSnapshot?(snapshot)

        runPlates(buffer, time: time, frameSize: frameSize, thermal: thermal)
    }

    // MARK: Per-track analysis

    private func analyseTrack(_ s: TrackState, view: PixelView, buffer: CVPixelBuffer, time: Double,
                              frameSize: CGSize, focal: Double?, plateReady: Bool) {
        s.ticks += 1
        let rect = s.track.rect
        let heightPx = rect.height * frameSize.height
        let widthPx = rect.width * frameSize.width

        switch s.track.category {
        case .veh:
            if (s.ticks - 1) % VisionPipeline.colourEvery == 0 {
                if heightPx >= 24, let colour = PixelAnalysis.vehicleColour(view, rect: rect),
                   let idx = VehicleColour.allCases.firstIndex(of: colour) {
                    s.colourVotes.append(idx)
                    if s.colourVotes.count > VisionPipeline.colourWindow { s.colourVotes.removeFirst() }
                    var counts = [Int](repeating: 0, count: VehicleColour.allCases.count)
                    for v in s.colourVotes { counts[v] += 1 }
                    if let best = counts.indices.max(by: { counts[$0] < counts[$1] }) {
                        s.track.colour = VehicleColour.allCases[best]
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
                s.track.signal = counts.max(by: { $0.value < $1.value })?.key ?? .unknown
            }
        default:
            break
        }

        if let focal, let r = Ranging.range(for: s.track, focal: focal, frameSize: frameSize) {
            Ranging.update(s, rawRange: r, time: time)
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

    private func runPlates(_ buffer: CVPixelBuffer, time: Double, frameSize: CGSize, thermal: ProcessInfo.ThermalState) {
        let interval: Int
        switch thermal {
        case .nominal, .fair: interval = 2
        case .serious: interval = 6
        default: return
        }
        guard detTick % interval == 0, plateFinder.isAvailable else { return }

        let candidates = tracker.states
            .filter { $0.confirmed && $0.track.category == .veh && $0.track.misses == 0
                && $0.track.rect.height * frameSize.height >= 50 }
            .sorted { $0.track.rect.width * $0.track.rect.height > $1.track.rect.width * $1.track.rect.height }
            .prefix(3)

        for s in candidates {
            let v = s.track.rect
            let found = plateFinder.detect(in: buffer, vehicle: v)
            s.track.plateChecks += 1
            guard let (plate, conf) = found, v.width > 0, v.height > 0 else { continue }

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
}
