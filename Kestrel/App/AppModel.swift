import Foundation
import Observation
import CoreGraphics
import QuartzCore
import CoreImage
import CoreVideo

@Observable
final class LiveDetections {
    var detections: [Detection] = []
    var frameSize = CGSize(width: 1080, height: 1920)
    var fps: Double = 0
    var detectFPS: Double = 0
    var inferenceMs: Double = 0
    var tracks: [Track] = []
    var totals = SessionTotals()
    var frameIndex = 0
    var trackerInfo = TrackerInfo()
    var debugTracks: [Track] = []
}

@Observable
final class AppModel {
    var cameraInfo = ""
    var statusMessage: String?
    var pipelineMode = "DET --"
    var plateStatus: String?
    var rateNotice: String?
    var lock: TargetLockState?
    var cameraSource = CameraSource(position: CameraPosition.stored, nightVision: false)

    let live = LiveDetections()
    let camera = CameraService()
    let context = ContextModel()
    let intel = IntelService()
    let pipeline = VisionPipeline()
    let recorder = ScreenRecorder()
    let nightVision = NightVisionModel()
    let ar = ARModel()
    let benchmark = DetectorBenchmark()

    @ObservationIgnored private lazy var coordinator = CaptureCoordinator(
        camera: camera, ar: ar, nightVision: nightVision, context: context, pipeline: pipeline,
        benchmark: benchmark
    )
    @ObservationIgnored private var started = false
    @ObservationIgnored private var modelError: String?
    @ObservationIgnored private var detCount = 0
    @ObservationIgnored private var detWindowStart = CACurrentMediaTime()

    func start() {
        guard !started else { return }
        started = true

        intel.lockDriver = self
        coordinator.connect(to: self)
        coordinator.start()
    }

    private func applyAR(_ active: Bool) {
        pipeline.setARMode(active)
        unlock()
        if active {
            camera.stop()
        } else {
            camera.resume()
        }
    }

    private func applySource(_ source: CameraSource) {
        let positionChanged = source.position != cameraSource.position
        let rearNightChanged = source.position == .back && source.nightVision != cameraSource.nightVision
        cameraSource = source
        nightVision.apply(source)
        pipeline.setSkipsVehicleJobs(source.position == .front || source.nightVision)
        pipeline.setNightVision(source.nightVision)
        if let status = pipeline.nightStatus { pipelineMode = status }
        if positionChanged || rearNightChanged { unlock() }
    }

    func pause() {
        camera.stop()
        ar.pause()
    }

    func resume() {
        guard started else { return }
        if ar.isActive {
            ar.resume()
        } else {
            camera.resume()
        }
    }

    private func handle(_ snapshot: PipelineSnapshot) {
        live.detections = snapshot.detections
        live.tracks = snapshot.tracks
        live.totals = snapshot.totals
        live.frameIndex = snapshot.frameIndex
        if pipelineMode != snapshot.mode { pipelineMode = snapshot.mode }
        if plateStatus != snapshot.plateStatus { plateStatus = snapshot.plateStatus }
        if rateNotice != snapshot.rateNotice { rateNotice = snapshot.rateNotice }
        live.trackerInfo = snapshot.tracker
        if !live.debugTracks.isEmpty || !snapshot.debugTracks.isEmpty { live.debugTracks = snapshot.debugTracks }
        live.frameSize = snapshot.frameSize
        live.inferenceMs = snapshot.inferenceMs
        if ar.isActive { ar.locator.update(tracks: snapshot.tracks) }
        feedIntel(snapshot)
        SessionLog.shared.record(snapshot.tracks, intel: { [intel] in intel.vehicles[$0] })

        detCount += 1
        let now = CACurrentMediaTime()
        if now - detWindowStart >= 1 {
            live.detectFPS = Double(detCount) / (now - detWindowStart)
            detCount = 0
            detWindowStart = now
        }
    }

    func lockTrack(id: Int) {
        guard let t = live.tracks.first(where: { $0.id == id }) else { return }
        if t.category == .veh {
            intel.lock(trackID: t.displayID)
        } else {
            if intel.lockedTrackID != nil { intel.unlock() }
            pipeline.targetLock.start(rect: t.predictedRect(at: CACurrentMediaTime()), track: t, origin: .manual)
        }
    }

    func lockPoint(_ point: CGPoint) {
        if intel.lockedTrackID != nil { intel.unlock() }
        pipeline.targetLock.start(atFramePoint: point)
    }

    func lockRect(_ rect: CGRect) {
        if intel.lockedTrackID != nil { intel.unlock() }
        pipeline.targetLock.start(rect: rect, track: nil, origin: .manual)
    }

    func unlock() {
        pipeline.targetLock.unlock()
        intel.unlock()
    }

    @ObservationIgnored private var identRequested: Set<Int> = []
    @ObservationIgnored private var pulsedLockID = -1

    private func applyLock(_ state: TargetLockState?) {
        lock = state
        if let state, state.phase == .locked {
            if state.id != pulsedLockID {
                pulsedLockID = state.id
                ar.requestPulse()
            }
        } else if state == nil {
            pulsedLockID = -1
        }
        guard let state, state.phase == .locked, let crop = state.referenceCrop,
              !identRequested.contains(state.id), CACurrentMediaTime() - state.startedAt > 0.5,
              max(crop.width, crop.height) >= 48 else { return }

        if let category = state.category, category == .veh || category == .ped || category == .cyc { return }
        if intel.identifyTarget(lockID: state.id, crop: crop) { identRequested.insert(state.id) }
    }

    private let sceneLock = NSLock()
    private var sceneContext: CIContext { Imaging.context }

    @ObservationIgnored private var sceneGrabs: [(CGImage?) -> Void] = []

    @ObservationIgnored private var gallerySeen: [Int: Int] = [:]
    @ObservationIgnored private var liveVehicleIDs: [Int: String] = [:]

    private func requestSceneFrame(_ deliver: @escaping (CGImage?) -> Void) {
        sceneLock.lock()
        sceneGrabs.append(deliver)
        sceneLock.unlock()
    }

    private func serviceSceneRequest(_ buffer: CVPixelBuffer) {
        sceneLock.lock()
        let grabs = sceneGrabs
        sceneGrabs = []
        sceneLock.unlock()
        guard !grabs.isEmpty else { return }
        grabs.forEach { $0(renderSceneFrame(buffer)) }
    }

    private func renderSceneFrame(_ buffer: CVPixelBuffer) -> CGImage? {
        let w = CGFloat(CVPixelBufferGetWidth(buffer))
        let h = CGFloat(CVPixelBufferGetHeight(buffer))
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 768 / max(w, h))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return sceneContext.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: floor(w * scale), height: floor(h * scale)))
    }

    private var pausesVehicleIntel: Bool { cameraSource.position == .front || cameraSource.nightVision }

    private func feedIntel(_ snapshot: PipelineSnapshot) {
        let now = CACurrentMediaTime()

        var live: [Int: String] = [:]
        let gallery = pipeline.gallery
        for t in snapshot.tracks where t.category == .veh && !pausesVehicleIntel {
            live[t.id] = t.displayID
            guard now - t.firstSeen > 0.4 else { continue }
            let version = gallery.version(of: t.id)
            guard version > 0, version != gallerySeen[t.id], let views = gallery.snapshot(of: t.id) else { continue }
            gallerySeen[t.id] = version
            intel.updateVehicle(trackID: t.displayID, gallery: views, colour: t.colour?.rawValue)
        }
        for (id, displayID) in liveVehicleIDs where live[id] == nil {
            intel.trackEnded(displayID)
            gallerySeen[id] = nil
        }
        liveVehicleIDs = live

        guard !pausesVehicleIntel else { return }
        intel.sceneTick(requestFrame: { [weak self] deliver in self?.requestSceneFrame(deliver) })
        intel.hostTick(requestFrame: { [weak self] deliver in self?.requestSceneFrame(deliver) })
    }
}

extension AppModel: TargetLockDriving {
    var hasActiveLock: Bool { pipeline.targetLock.isActive }

    @discardableResult
    func lockTrack(displayID: String, watchLabel: String?) -> Bool {
        guard let t = live.tracks.first(where: { $0.displayID == displayID }) else { return false }
        pipeline.targetLock.start(
            rect: t.predictedRect(at: CACurrentMediaTime()), track: t,
            origin: watchLabel == nil ? .manual : .watchlist, watchLabel: watchLabel
        )
        return true
    }

    func unlockTarget() {
        pipeline.targetLock.unlock()
    }
}

extension AppModel: CaptureEventSink {
    func tap(_ buffer: CVPixelBuffer) {
        serviceSceneRequest(buffer)
    }

    func captureFPSChanged(_ fps: Double) {
        live.fps = fps
    }

    func cameraInfoChanged(_ text: String) {
        cameraInfo = text
        statusMessage = modelError
    }

    func arInfoChanged(_ text: String) {
        cameraInfo = text
    }

    func captureFailed(_ text: String) {
        statusMessage = text
    }

    func cameraSourceChanged(_ source: CameraSource) {
        applySource(source)
    }

    func ambientLightChanged(_ value: Float) {
        nightVision.receiveAmbient(value)
        if let status = pipeline.nightStatus, pipelineMode != status { pipelineMode = status }
    }

    func arActiveChanged(_ active: Bool) {
        applyAR(active)
    }

    func arFailed(_ text: String) {
        statusMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.statusMessage == text { self?.statusMessage = nil }
        }
    }

    func pipelineProduced(_ snapshot: PipelineSnapshot) {
        handle(snapshot)
    }

    func pipelineLockChanged(_ state: TargetLockState?) {
        applyLock(state)
    }

    func pipelineLoadErrorChanged(_ error: String?) {
        let previous = modelError
        modelError = error
        if let error {
            statusMessage = error
        } else if previous != nil, statusMessage == previous {
            statusMessage = nil
        }
    }
}