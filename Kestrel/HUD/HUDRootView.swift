import SwiftUI
import QuartzCore

struct HUDRootView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var intel: IntelService
    @State private var showSettings = false
    @AppStorage(SettingsKey.trackerDebug) private var trackerDebug = false
    @AppStorage(SettingsKey.perfDebug) private var perfDebug = false

    // Touch state for the lock gestures.
    @State private var touchStart: CGPoint?
    @State private var touchNow: CGPoint?
    @State private var touchBegan = 0.0
    @State private var lastTapTime = 0.0
    @State private var lastTapPoint = CGPoint.zero

    private static let dragThreshold: CGFloat = 14
    private static let longPress = 0.6
    private static let doubleTap = 0.35

    /// Tracked boxes that can be tapped to lock. Normalized rects, top-left origin.
    private var tapTargets: [(id: String, rect: CGRect)] {
        let now = CACurrentMediaTime()
        return model.tracks.filter { $0.isVisible(at: now) }.map { (id: String($0.id), rect: $0.predictedRect(at: now)) }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(camera: model.camera)
                .ignoresSafeArea()
            OverlayLayer(tracks: model.tracks, frameSize: model.frameSize,
                         intel: intel.vehicles, callouts: intel.callouts,
                         lockSource: { [pipeline = model.pipeline] in pipeline.targetLock.snapshot() })
                .ignoresSafeArea()
            if trackerDebug {
                TrackerDebugLayer(tracks: model.tracks, debugTracks: model.debugTracks, frameSize: model.frameSize)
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

            // Panels respect the safe areas (Dynamic Island, home indicator); the camera stays full-bleed.
            VStack(spacing: 0) {
                TopBar(onSettings: { showSettings = true })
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
        .sheet(isPresented: $showSettings) { SettingsView().environmentObject(intel) }
    }

    // MARK: Lock gestures

    /// Rubber band while the finger is dragging.
    private var drawnRect: CGRect? {
        guard let a = touchStart, let b = touchNow, hypot(b.x - a.x, b.y - a.y) > Self.dragThreshold else { return nil }
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private func touchEnded(_ end: CGPoint, size: CGSize) {
        guard let start = touchStart else { return }
        let held = CACurrentMediaTime() - touchBegan
        touchStart = nil
        touchNow = nil
        let moved = hypot(end.x - start.x, end.y - start.y)
        let frameSize = model.frameSize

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

        // Two quick taps in the same place: let go of the target.
        if now - lastTapTime < Self.doubleTap, hypot(start.x - lastTapPoint.x, start.y - lastTapPoint.y) < 50 {
            lastTapTime = 0
            model.unlock()
            return
        }
        lastTapTime = now
        lastTapPoint = start

        if onLock {
            // Tap or long press on the locked box.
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

    /// Cards sit at the bottom edge, inside the safe area, so the middle of the picture stays clear.
    private var bottomStack: some View {
        VStack(alignment: .leading, spacing: 8) {
            HostVehicleCard(intel: intel)
            LockCard(model: model, intel: intel, lock: model.lock)
            if trackerDebug || perfDebug {
                DebugInfoView(model: model, tracker: trackerDebug, perf: perfDebug)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}
