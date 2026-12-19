import SwiftUI
import QuartzCore

struct AROverlayContext {
    let pose: ARPose
    let blend: Double
}

@MainActor
@Observable
final class ARModel {
    private(set) var isActive = false
    private(set) var status = ARTrackingStatus.starting

    let world: ARWorldState
    let controller: ARSessionController
    let locator: ARTrackLocator
    let scene = ARScene()

    @ObservationIgnored var onActiveChange: ((Bool) -> Void)?
    @ObservationIgnored var onFailure: ((String) -> Void)?

    @ObservationIgnored private var started = false
    @ObservationIgnored private var boxesEnabled = true
    @ObservationIgnored private var settingsObservation: SettingsObservation?

    init() {
        let world = ARWorldState()
        let controller = ARSessionController(world: world)
        self.world = world
        self.controller = controller
        locator = ARTrackLocator(session: controller.session, world: world)
        controller.scene = scene
        controller.onStatus = { [weak self] status in
            DispatchQueue.main.async { self?.status = status }
        }
        controller.onFailure = { [weak self] text in
            DispatchQueue.main.async { self?.fail(text) }
        }
        settingsObservation = SettingsStore.standard.observeOnMain(
            ARKey.all + [NightVisionKey.nightVision, NightVisionKey.cameraPosition]
        ) { [weak self] in
            self?.refresh()
        }
    }

    var statusTag: String { isActive ? world.trackingStatus.tag : "OFF" }

    func start() {
        started = true
        refresh()
    }

    func pause() {
        guard isActive else { return }
        controller.pause()
    }

    func resume() {
        guard isActive else { return }
        controller.run(reset: false)
    }

    func requestPulse() {
        guard isActive else { return }
        world.requestPulse()
    }

    func overlayContext(now: Double) -> AROverlayContext? {
        guard isActive, boxesEnabled, let pose = world.latest() else { return nil }
        return AROverlayContext(pose: pose, blend: world.worldBlend(now: now))
    }

    func anchoredRect(of id: Int, now: Double) -> CGRect? {
        guard isActive, boxesEnabled, world.trackingStatus.isNormal, let pose = world.latest() else { return nil }
        return locator.placement(of: id, pose: pose, now: now)?.rect
    }

    private func refresh() {
        let effects = ARSettings.effects
        boxesEnabled = effects.boxes3D
        world.effects = effects
        guard ARSupport.isAvailable else { return }
        if ARSettings.enabled, NightVisionSettings.enabled || CameraPosition.stored == .front {
            ARSettings.enabled = false
            return
        }
        let wanted = started && ARSettings.enabled
        guard wanted != isActive else { return }
        world.reset()
        locator.reset()
        scene?.reset()
        if wanted {
            world.setOrientation(Self.interfaceOrientation())
            status = .starting
            isActive = true
            onActiveChange?(true)
            controller.run(reset: true)
        } else {
            isActive = false
            controller.pause()
            onActiveChange?(false)
        }
    }

    func reportRendererFailure() {
        fail("AR view could not start")
    }

    private func fail(_ text: String) {
        guard isActive else { return }
        ARSettings.enabled = false
        onFailure?(text)
    }

    private static func interfaceOrientation() -> UIInterfaceOrientation {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.interfaceOrientation ?? .portrait
    }
}
