import Foundation
import CoreGraphics
import QuartzCore
import Observation

@MainActor
@Observable
final class HostVehicleIdentifier {
    private static var hostInterval: CFTimeInterval { QuotaManager.shared.isFree ? 12 : 4 }
    private static var hostConfirmedInterval: CFTimeInterval { QuotaManager.shared.isFree ? 60 : 20 }

    private(set) var host = HostVehicleState()

    @ObservationIgnored private var evidence = HostEvidence()
    @ObservationIgnored private var active = false
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var queued = false
    @ObservationIgnored private var grabID = 0
    @ObservationIgnored private var lastHostAt: CFTimeInterval = 0
    @ObservationIgnored private var hostStart: CFTimeInterval = 0

    private let requests: IntelRequestQueue

    init(requests: IntelRequestQueue) {
        self.requests = requests
    }

    func tick(requestFrame: (_ deliver: @escaping SceneFrameDelivery) -> Void) {
        guard Settings.hostVehicleMode else {
            if active { reset() }
            return
        }
        active = true
        guard Settings.intelEnabled, !busy else { return }

        let now = CACurrentMediaTime()
        let cloudOK = requests.isOnline && !requests.usableRoutes(kind: .host, now: now).isEmpty && now >= requests.netBlockedUntil
        let local = !cloudOK && OnDeviceVehicleID.isAvailable
        guard local || cloudOK else { return }
        let interval = host.confirmed ? Self.hostConfirmedInterval : Self.hostInterval
        guard now - lastHostAt >= interval else { return }

        if hostStart == 0 { hostStart = now }
        lastHostAt = now
        busy = true
        grabID += 1
        let currentGrab = grabID
        requestFrame { [weak self] image in
            DispatchQueue.main.async { self?.frameArrived(image, grabID: currentGrab, local: local) }
        }
    }

    func releaseStale(now: CFTimeInterval) {
        if busy, !queued, now - lastHostAt > 2 { busy = false }
    }

    private func reset() {
        active = false
        busy = false
        queued = false
        hostStart = 0
        lastHostAt = 0
        evidence = HostEvidence()
        host = HostVehicleState()
    }

    private func frameArrived(_ image: CGImage?, grabID: Int, local: Bool) {
        guard grabID == self.grabID, busy, !queued else { return }
        guard let image else {
            busy = false
            lastHostAt = CACurrentMediaTime() - Self.hostInterval + 0.5
            return
        }
        queued = true
        if local {
            Task { [weak self] in
                let guess = try? await OnDeviceVehicleID.identify(image)
                await MainActor.run {
                    if let guess {
                        self?.apply(guess, onDevice: true)
                    } else {
                        self?.busy = false
                        self?.queued = false
                    }
                }
            }
            return
        }
        let routes = requests.usableRoutes(kind: .host)
        let media = IntelRequestQueue.mediaResolution(GeminiClient.mediumRes)
        let reset: () -> Void = { [weak self] in
            self?.busy = false
            self?.queued = false
        }
        guard !routes.isEmpty else {
            reset()
            return
        }
        requests.enqueue(IntelJob(kind: .host, routes: routes, ttl: 12, isStale: { !Settings.hostVehicleMode || !Settings.intelEnabled }, onStale: reset, work: { [weak self] route in
            let guess = try await HostVehicleIdentifier.queryHost(route: route, frame: image, media: media)
            await MainActor.run { self?.apply(guess) }
        }, onFail: reset))
    }

    private func apply(_ guess: HostGuess, onDevice: Bool = false) {
        busy = false
        queued = false
        guard active else { return }
        var next = evidence.add(guess, elapsed: max(0, CACurrentMediaTime() - hostStart))
        next.onDevice = onDevice
        host = next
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
}
