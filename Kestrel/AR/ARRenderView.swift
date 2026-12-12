import SwiftUI
import MetalKit

struct ARRenderView: UIViewRepresentable {
    let model: ARModel

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        if let renderer = ARRenderer(view: view, model: model) {
            context.coordinator.renderer = renderer
        } else {
            DispatchQueue.main.async { model.reportRendererFailure() }
        }
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        uiView.isPaused = true
        uiView.delegate = nil
        coordinator.renderer = nil
    }

    final class Coordinator {
        var renderer: ARRenderer?
    }
}

struct ARHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(HUDStyle.fgDim)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(.ultraThinMaterial))
            .allowsHitTesting(false)
    }
}
