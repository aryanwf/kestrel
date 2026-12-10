import SwiftUI
import QuartzCore

struct HUDRootView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var intel: IntelService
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

            if let message = model.statusMessage {
                Text(message)
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundColor(HUDStyle.amber)
                    .multilineTextAlignment(.center)
                    .padding(12)
                    .background(Color.black.opacity(0.85))
                    .padding(24)
            }
        }
        .overlay(alignment: .topLeading) { ContextHeader() }
        .overlay(alignment: .bottom) { footer }
        .overlay(alignment: .topTrailing) { settingsButton }
        .sheet(isPresented: $showSettings) { SettingsView() }
    }

    private var settingsButton: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(HUDStyle.amber)
                    .frame(width: 36, height: 36)
                    .background(Color.black.opacity(0.6))
            }
            Text(intel.intelStatus)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(intel.intelStatus.hasSuffix("ONLINE") ? .green : HUDStyle.amber)
                .padding(.horizontal, 4)
                .background(Color.black.opacity(0.6))
        }
        .padding(.top, 8)
        .padding(.trailing, 8)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Text("KESTREL")
                .foregroundColor(HUDStyle.amber)
            Text("FPS \(Int(model.fps.rounded()))")
            Text("DET \(Int(model.detectFPS.rounded()))")
            Text("INF \(String(format: "%.1f", model.inferenceMs))MS")
            Text("OBJ \(model.detections.count)")
            if !model.cameraInfo.isEmpty {
                Text(model.cameraInfo)
            }
        }
        .font(.system(size: 11, weight: .semibold, design: .monospaced))
        .foregroundColor(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black)
    }
}
