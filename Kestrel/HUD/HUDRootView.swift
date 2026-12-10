import SwiftUI
import QuartzCore

struct HUDRootView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var intel: IntelService
    @StateObject private var reads = ReadsLog()
    @State private var showSettings = false
    @AppStorage(SettingsKey.trackerDebug) private var trackerDebug = false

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
                         lockSource: { [pipeline = model.pipeline] in pipeline.targetLock.snapshot() },
                         lockIdents: intel.targetIdents)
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
                            .fill(HUDStyle.red.opacity(0.12))
                            .allowsHitTesting(false)
                        Path(rect)
                            .stroke(HUDStyle.red, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                            .allowsHitTesting(false)
                    }
                }
            }
            .ignoresSafeArea()

            // Panels respect the safe areas (Dynamic Island, home indicator); the camera stays full-bleed.
            GeometryReader { geo in
                let landscape = geo.size.width > geo.size.height
                VStack(spacing: 0) {
                    HeaderView(model: model, landscape: landscape) { showSettings = true }
                    Spacer(minLength: 0)
                    bottomStack(landscape: landscape)
                }
            }

            if let message = model.statusMessage {
                Text(message)
                    .font(HUDStyle.font(14, .bold))
                    .foregroundColor(HUDStyle.amber)
                    .multilineTextAlignment(.center)
                    .padding(12)
                    .background(Color.black.opacity(0.85))
                    .padding(24)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: model.frameIndex) { _, _ in
            reads.ingest(model.tracks, intel: intel.vehicles)
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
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

    @ViewBuilder
    private func bottomStack(landscape: Bool) -> some View {
        VStack(spacing: 5) {
            if landscape {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HostVehiclePanel(intel: intel, landscape: true)
                        SubjectPanel(model: model, intel: intel, landscape: true, lock: model.lock)
                    }
                    Spacer(minLength: 0)
                    RecentReadsPanel(reads: reads, landscape: true)
                }
            } else {
                HostVehiclePanel(intel: intel, landscape: false)
                SubjectPanel(model: model, intel: intel, landscape: false, lock: model.lock)
                RecentReadsPanel(reads: reads, landscape: false)
            }
            FooterView(model: model, landscape: landscape)
        }
        .padding(.horizontal, 8)
        .padding(.top, 14)
        .padding(.bottom, 4)
        .background(
            LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: [.bottom, .horizontal])
                .allowsHitTesting(false)
        )
    }
}
