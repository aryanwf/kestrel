import Foundation
import CoreVideo

protocol FrameProcessing: AnyObject, Sendable {
    var nightStatus: String? { get }
    func process(_ buffer: CVPixelBuffer, captureTime: Double)
    func setFieldOfView(_ degrees: Double)
    func setSceneLight(_ value: Float)
    func setScanActive(_ active: Bool)
}

extension VisionPipeline: FrameProcessing {}

protocol FrameTapping: AnyObject, Sendable {
    func tap(_ buffer: CVPixelBuffer)
}

@MainActor
protocol CaptureEventHandling: AnyObject, Sendable {
    func captureFPSChanged(_ fps: Double)
    func cameraInfoChanged(_ text: String)
    func arInfoChanged(_ text: String)
    func captureFailed(_ text: String)
    func cameraSourceChanged(_ source: CameraSource)
    func ambientLightChanged(_ value: Float)
    func arActiveChanged(_ active: Bool)
    func arFailed(_ text: String)
}

@MainActor
protocol PipelineEventHandling: AnyObject, Sendable {
    func pipelineProduced(_ snapshot: PipelineSnapshot)
    func pipelineLockChanged(_ state: TargetLockState?)
    func pipelineLoadErrorChanged(_ error: String?)
}

typealias CaptureEventSink = CaptureEventHandling & PipelineEventHandling

@MainActor
final class CaptureCoordinator {
    private let camera: CameraService
    private let ar: ARModel
    private let nightVision: NightVisionModel
    private let context: ContextModel
    private let pipeline: VisionPipeline

    init(camera: CameraService, ar: ARModel, nightVision: NightVisionModel, context: ContextModel, pipeline: VisionPipeline) {
        self.camera = camera
        self.ar = ar
        self.nightVision = nightVision
        self.context = context
        self.pipeline = pipeline
    }

    func connect(to sink: any CaptureEventSink, frameTap: any FrameTapping) {
        connectPipeline(pipeline, to: sink)
        connectCamera(to: sink, frames: pipeline, tap: frameTap)
        connectScan(frames: pipeline)
        connectAR(to: sink, frames: pipeline, tap: frameTap)
    }

    func start() {
        context.start(camera: camera)
        camera.start()
        ar.start()
    }

    private func connectPipeline(_ pipeline: VisionPipeline, to sink: any CaptureEventSink) {
        pipeline.onLoadError = { @Sendable [weak sink] error in
            DispatchQueue.main.async { sink?.pipelineLoadErrorChanged(error) }
        }
        pipeline.egoSpeed = { @Sendable [context] in context.egoSpeedMps }
        pipeline.targetLock.onChange = { @Sendable [weak sink] state in
            DispatchQueue.main.async { sink?.pipelineLockChanged(state) }
        }
        pipeline.onSnapshot = { @Sendable [weak sink] snapshot in
            DispatchQueue.main.async { sink?.pipelineProduced(snapshot) }
        }
    }

    private func connectCamera(to sink: any CaptureEventSink, frames: any FrameProcessing, tap: any FrameTapping) {
        camera.egoSpeed = { @Sendable [context] in context.egoSpeedMps }
        camera.onFrame = { @Sendable [weak camera] buffer in
            tap.tap(buffer)
            frames.process(buffer, captureTime: camera?.lastCaptureTime ?? 0)
        }
        camera.onDepth = { @Sendable [nightVision] frame in
            nightVision.engine?.ingest(frame)
        }
        camera.onAmbientLight = { @Sendable [weak sink] value in
            frames.setSceneLight(value)
            DispatchQueue.main.async { sink?.ambientLightChanged(value) }
        }
        camera.onSource = { @Sendable [weak sink] source in
            DispatchQueue.main.async { sink?.cameraSourceChanged(source) }
        }
        camera.onFieldOfView = { @Sendable degrees in
            frames.setFieldOfView(degrees)
        }
        camera.onFPS = { @Sendable [weak sink] value in
            DispatchQueue.main.async { sink?.captureFPSChanged(value) }
        }
        camera.onInfo = { @Sendable [weak sink] text in
            DispatchQueue.main.async { sink?.cameraInfoChanged(text) }
        }
        camera.onError = { @Sendable [weak sink] text in
            DispatchQueue.main.async { sink?.captureFailed(text) }
        }
    }

    private func connectScan(frames: any FrameProcessing) {
        nightVision.scan.onActiveChange = { @Sendable active in
            frames.setScanActive(active)
        }
        nightVision.scan.onCameraRelease = { @Sendable [camera] released in
            if released { camera.stop() } else { camera.resume() }
        }
        nightVision.scan.onCaptureLock = { @Sendable [camera] locked in
            camera.setScanLock(locked)
        }
    }

    private func connectAR(to sink: any CaptureEventSink, frames: any FrameProcessing, tap: any FrameTapping) {
        ar.controller.onFrame = { @Sendable buffer, captureTime in
            tap.tap(buffer)
            frames.process(buffer, captureTime: captureTime)
        }
        ar.controller.onFieldOfView = { @Sendable degrees in
            frames.setFieldOfView(degrees)
        }
        ar.controller.onFPS = { @Sendable [weak sink] value in
            DispatchQueue.main.async { sink?.captureFPSChanged(value) }
        }
        ar.controller.onInfo = { @Sendable [weak sink] text in
            DispatchQueue.main.async { sink?.arInfoChanged(text) }
        }
        ar.onActiveChange = { [weak sink] active in
            sink?.arActiveChanged(active)
        }
        ar.onFailure = { [weak sink] text in
            sink?.arFailed(text)
        }
    }
}
