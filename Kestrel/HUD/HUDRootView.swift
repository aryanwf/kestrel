import SwiftUI
import QuartzCore

struct HUDRootView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var intel: IntelService
    @StateObject private var reads = ReadsLog()
    @State private var showSettings = false

    /// Vehicle boxes that can be tapped to lock. Normalized rects, top-left origin.
    private var tapTargets: [(id: String, rect: CGRect)] {
        let now = CACurrentMediaTime()
        return model.tracks.filter { $0.category == .veh }.map { (id: $0.displayID, rect: $0.predictedRect(at: now)) }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(camera: model.camera)
                .ignoresSafeArea()
            OverlayLayer(tracks: model.tracks, frameSize: model.frameSize,
                         intel: intel.vehicles, target: intel.target, callouts: intel.callouts)
                .ignoresSafeArea()

            GeometryReader { geo in
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { value in
                        if let id = HUDGeometry.hitTest(point: value.location, items: tapTargets, viewSize: geo.size, frameSize: model.frameSize) {
                            intel.toggleLock(trackID: id)
                        }
                    })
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
            reads.ingest(model.tracks)
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
    }

    @ViewBuilder
    private func bottomStack(landscape: Bool) -> some View {
        VStack(spacing: 5) {
            if landscape {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HostVehiclePanel(intel: intel, landscape: true)
                        SubjectPanel(model: model, intel: intel, landscape: true)
                    }
                    Spacer(minLength: 0)
                    RecentReadsPanel(reads: reads, landscape: true)
                }
            } else {
                HostVehiclePanel(intel: intel, landscape: false)
                SubjectPanel(model: model, intel: intel, landscape: false)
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
