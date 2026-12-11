import SwiftUI
import AVFoundation
import QuartzCore

final class DisplayLinkProxy: NSObject {
    private let handler: (Double) -> Void

    init(_ handler: @escaping (Double) -> Void) {
        self.handler = handler
    }

    @objc func fire(_ link: CADisplayLink) {
        handler(link.targetTimestamp)
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var follow: FollowCamera?
    private var link: CADisplayLink?

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else { return }
        let proxy = DisplayLinkProxy { [weak self] time in self?.followTick(time) }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.fire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func followTick(_ time: Double) {
        guard let follow, follow.advance(now: time, viewSize: bounds.size) else { return }
        transform = follow.transform
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: CameraService
    var follow: FollowCamera?

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.backgroundColor = .black
        view.follow = follow
        camera.attach(previewLayer: view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.follow = follow
    }
}
