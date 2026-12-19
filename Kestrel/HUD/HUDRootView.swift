import SwiftUI
import QuartzCore

struct HUDRootView: View {
    @Environment(AppModel.self) private var model
    @Environment(IntelService.self) private var intel
    @Environment(UpdateChecker.self) private var updater
    @Environment(ARModel.self) private var ar
    @State private var showSettings = false
    @AppStorage(SettingsKey.trackerDebug) private var trackerDebug: Bool
    @AppStorage(SettingsKey.perfDebug) private var perfDebug: Bool

    @State private var follow = FollowCamera()
    @State private var touchStart: CGPoint?
    @State private var touchNow: CGPoint?
    @State private var touchBegan = 0.0
    @State private var lastTapTime = 0.0
    @State private var lastTapPoint = CGPoint.zero

    private static let dragThreshold: CGFloat = 14
    private static let longPress = 0.6
    private static let doubleTap = 0.35

    private var tapTargets: [(id: String, rect: CGRect)] {
        let now = CACurrentMediaTime()
        return model.live.tracks.filter { $0.isVisible(at: now) }.map {
            (id: String($0.id), rect: ar.anchoredRect(of: $0.id, now: now) ?? $0.predictedRect(at: now))
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(camera: model.camera, follow: follow)
                .ignoresSafeArea()
            if ar.isActive {
                ARRenderView(model: ar)
                    .ignoresSafeArea()
            }
            if !model.cameraSource.nightVision {
                DetectionOverlay(live: model.live, intel: intel, pipeline: model.pipeline,
                                 follow: ar.isActive ? nil : follow, ar: ar.isActive ? ar : nil)
                    .ignoresSafeArea()
            }
            if trackerDebug {
                LiveTrackerDebugLayer(live: model.live)
                    .ignoresSafeArea()
            }

            GeometryReader { geo in
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    if touchStart == nil {
                                        touchStart = value.startLocation
                                        touchBegan = CACurrentMediaTime()
                                    }
                                    touchNow = value.location
                                }
                                .onEnded { value in
                                    touchEnded(value.location, size: geo.size)
                                }
                        )
                    if let rect = drawnRect {
                        Path(rect)
                            .fill(HUDStyle.accent.opacity(0.1))
                            .allowsHitTesting(false)
                        Path(roundedRect: rect, cornerRadius: HUDStyle.boxRadius, style: .continuous)
                            .stroke(HUDStyle.accent, style: StrokeStyle(lineWidth: HUDStyle.boxLine, dash: [6, 4]))
                            .allowsHitTesting(false)
                    }
                }
            }
            .ignoresSafeArea()

            if model.cameraSource.nightVision {
                NightVisionView(model: model.nightVision)
                    .ignoresSafeArea()
            }
            LiveNightVisionOverlay(night: model.nightVision, live: model.live)

            VStack(spacing: 0) {
                TopBar(onSettings: { showSettings = true }, clips: model.nightVision.clips)
                UpdateBanner()
                    .animation(.easeInOut(duration: 0.2), value: updater.updateAvailable)
                if let notice = model.rateNotice {
                    RateNotice(text: notice)
                        .transition(.opacity)
                }
                if ar.isActive, let hint = ar.status.hint {
                    ARHint(text: hint)
                        .transition(.opacity)
                }
                Spacer(minLength: 0)
                bottomStack
            }

            if let message = model.statusMessage {
                Text(message)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(24)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView().environment(intel).environment(updater).environment(model.benchmark) }
        .animation(.easeInOut(duration: 0.25), value: ar.status)
        .onAppear {
            follow.lockSource = { [pipeline = model.pipeline] in pipeline.targetLock.snapshot() }
            follow.frameSize = { [live = model.live] in live.frameSize }
        }
        .onChange(of: ar.isActive) { _, active in
            if active {
                follow.lockSource = nil
            } else {
                follow.lockSource = { [pipeline = model.pipeline] in pipeline.targetLock.snapshot() }
            }
        }
    }

    private var drawnRect: CGRect? {
        guard let a = touchStart, let b = touchNow, hypot(b.x - a.x, b.y - a.y) > Self.dragThreshold else { return nil }
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private func touchEnded(_ screenEnd: CGPoint, size: CGSize) {
        guard let screenStart = touchStart else { return }
        let held = CACurrentMediaTime() - touchBegan
        touchStart = nil
        touchNow = nil
        let moved = hypot(screenEnd.x - screenStart.x, screenEnd.y - screenStart.y)
        let start = follow.original(screenStart)
        let end = follow.original(screenEnd)
        let frameSize = model.live.frameSize

        if moved > Self.dragThreshold {
            let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(start.x - end.x), height: abs(start.y - end.y))
            if rect.width >= 24, rect.height >= 24 {
                model.lockRect(HUDGeometry.frameRect(rect, viewSize: size, frameSize: frameSize))
            }
            return
        }

        let now = CACurrentMediaTime()
        let lockedRect = model.pipeline.targetLock.snapshot().flatMap { s -> CGRect? in
            s.phase == .lost ? nil : HUDGeometry.viewRect(s.predictedRect(at: now), viewSize: size, frameSize: frameSize).insetBy(dx: -14, dy: -14)
        }
        let onLock = lockedRect?.contains(start) ?? false

        if now - lastTapTime < Self.doubleTap, hypot(start.x - lastTapPoint.x, start.y - lastTapPoint.y) < 50 {
            lastTapTime = 0
            ar.requestPulse()
            model.unlock()
            return
        }
        lastTapTime = now
        lastTapPoint = start

        if onLock {
            model.unlock()
            return
        }
        if held >= Self.longPress { return }

        if let id = HUDGeometry.hitTest(point: start, items: tapTargets, viewSize: size, frameSize: frameSize), let trackID = Int(id) {
            model.lockTrack(id: trackID)
        } else {
            model.lockPoint(HUDGeometry.framePoint(start, viewSize: size, frameSize: frameSize))
        }
    }

    private var bottomStack: some View {
        VStack(alignment: .leading, spacing: 8) {
            HostVehicleCard(intel: intel)
            LockCard(model: model, intel: intel)
            if trackerDebug || perfDebug {
                DebugInfoView(model: model, tracker: trackerDebug, perf: perfDebug)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}

private struct DetectionOverlay: View {
    let live: LiveDetections
    let intel: IntelService
    let pipeline: VisionPipeline
    let follow: FollowCamera?
    let ar: ARModel?

    var body: some View {
        OverlayLayer(tracks: live.tracks, frameSize: live.frameSize,
                     intel: intel.vehicles, callouts: intel.callouts,
                     lockSource: { [pipeline] in pipeline.targetLock.snapshot() },
                     follow: follow, ar: ar)
    }
}

private struct LiveTrackerDebugLayer: View {
    let live: LiveDetections

    var body: some View {
        TrackerDebugLayer(tracks: live.tracks, debugTracks: live.debugTracks, frameSize: live.frameSize)
    }
}

private struct LiveNightVisionOverlay: View {
    let night: NightVisionModel
    let live: LiveDetections

    var body: some View {
        NightVisionOverlay(night: night, tracks: live.tracks, frameSize: live.frameSize)
    }
}

struct RateNotice: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundColor(HUDStyle.amber)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(.ultraThinMaterial))
            .allowsHitTesting(false)
            .animation(.easeInOut(duration: 0.2), value: text)
    }
}
