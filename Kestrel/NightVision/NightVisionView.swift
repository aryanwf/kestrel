import SwiftUI
import MetalKit

struct NightVisionView: UIViewRepresentable {
    let model: NightVisionModel

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.backgroundColor = .black
        if let engine = model.engine, let renderer = NightVisionRenderer(view: view, engine: engine) {
            renderer.onProjected = { [weak model] clusters in model?.setProjected(clusters) }
            renderer.scan = model.scan
            renderer.stabiliser = StabilisedView(engine: engine)
            context.coordinator.renderer = renderer
        } else {
            DispatchQueue.main.async { model.markRendererFailed() }
        }

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch(_:)))
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.reset))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
        view.addGestureRecognizer(doubleTap)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        uiView.isPaused = true
        uiView.delegate = nil
        coordinator.renderer = nil
    }

    final class Coordinator: NSObject {
        var renderer: NightVisionRenderer?

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            renderer?.orbit(by: CGSize(width: gesture.translation(in: view).x, height: gesture.translation(in: view).y))
            gesture.setTranslation(.zero, in: view)
        }

        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            renderer?.pinch(by: gesture.scale)
            gesture.scale = 1
        }

        @objc func reset() {
            renderer?.resetView()
        }
    }
}
