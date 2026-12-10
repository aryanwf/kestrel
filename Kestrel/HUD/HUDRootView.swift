import SwiftUI

struct HUDRootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(camera: model.camera)
                .ignoresSafeArea()
            OverlayLayer(detections: model.detections, frameSize: model.frameSize)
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
