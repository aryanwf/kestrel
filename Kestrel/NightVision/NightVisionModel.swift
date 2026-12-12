import SwiftUI
import QuartzCore

final class NightVisionModel: ObservableObject {
    @Published private(set) var source = CameraSource(position: .back, nightVision: false)
    @Published private(set) var clusters: [ProjectedCluster] = []
    @Published private(set) var nearest: Float?
    @Published private(set) var validFraction: Float = 0
    @Published private(set) var ambientLight: Float = 1
    @Published private(set) var suggesting = false
    @Published private(set) var rendererFailed = false

    let engine: NightVisionEngine?
    let scan: ScanSession
    let clips: ClipRecorder

    private var darkSamples = 0
    private var suggestionDismissed = false

    private static let darkThreshold: Float = 0.05
    private static let litThreshold: Float = 0.12
    private static let darkSamplesNeeded = 8

    var isActive: Bool { source.nightVision }

    init() {
        let created = NightVisionEngine()
        engine = created
        scan = ScanSession(engine: created)
        clips = ClipRecorder(engine: created)
        engine?.onSummary = { [weak self] summary in
            DispatchQueue.main.async { self?.receive(summary) }
        }
    }

    func apply(_ newSource: CameraSource) {
        guard newSource != source else { return }
        let left = source.nightVision && !newSource.nightVision
        let positionChanged = source.position != newSource.position
        source = newSource
        if !newSource.nightVision || positionChanged { scan.cancel() }
        clips.setEnabled(newSource.nightVision)
        if newSource.nightVision { suggesting = false }
        if left || !newSource.nightVision {
            engine?.reset()
            clusters = []
            nearest = nil
            validFraction = 0
        }
        rendererFailed = false
        if positionChanged {
            suggesting = false
            darkSamples = 0
            suggestionDismissed = false
        }
    }

    func receiveAmbient(_ value: Float) {
        ambientLight += (value - ambientLight) * 0.5
        guard !source.nightVision, NightVisionSupport.isAvailable(at: source.position) else {
            suggesting = false
            return
        }
        if ambientLight > Self.litThreshold {
            darkSamples = 0
            suggestionDismissed = false
            suggesting = false
        } else if ambientLight < Self.darkThreshold {
            darkSamples += 1
            if darkSamples >= Self.darkSamplesNeeded, !suggestionDismissed, NightVisionSettings.autoSuggest {
                suggesting = true
            }
        }
    }

    func dismissSuggestion() {
        suggestionDismissed = true
        suggesting = false
    }

    func acceptSuggestion() {
        suggesting = false
        NightVisionSettings.enabled = true
    }

    func setProjected(_ projected: [ProjectedCluster]) {
        guard source.nightVision, projected != clusters else { return }
        clusters = projected
        let closest = projected.map { $0.depth }.min()
        if nearest != closest { nearest = closest }
    }

    func markRendererFailed() {
        rendererFailed = true
    }

    var secondsSinceDepth: Double {
        guard let engine else { return .infinity }
        let last = engine.lastFrameWallTime
        return last > 0 ? CACurrentMediaTime() - last : .infinity
    }

    private func receive(_ summary: DepthSummary) {
        guard source.nightVision else { return }
        if validFraction != summary.validFraction { validFraction = summary.validFraction }
    }
}
