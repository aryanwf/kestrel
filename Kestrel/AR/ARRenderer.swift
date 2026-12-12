import ARKit
import MetalKit
import QuartzCore
import simd
import UIKit

final class ARRenderer: NSObject, MTKViewDelegate {
    private let session: ARSession
    private let world: ARWorldState
    private let queue: MTLCommandQueue
    private let backgroundPipeline: MTLRenderPipelineState
    private let inflight = DispatchSemaphore(value: 3)
    private var textureCache: CVMetalTextureCache?
    private var frameIndex = 0

    init?(view: MTKView, model: ARModel) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "arBackgroundVertex"),
              let fragment = library.makeFunction(name: "arBackgroundFragment") else { return nil }

        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isOpaque = true
        view.preferredFramesPerSecond = 60

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)

        session = model.controller.session
        world = model.world
        self.queue = queue
        backgroundPipeline = pipeline
        textureCache = cache
        super.init()
        view.delegate = self
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let frame = session.currentFrame,
              let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor else { return }
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }

        let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
        world.setOrientation(orientation)

        inflight.wait()
        guard let commands = queue.makeCommandBuffer() else {
            inflight.signal()
            return
        }

        let luma = texture(frame.capturedImage, plane: 0, format: .r8Unorm)
        let chroma = texture(frame.capturedImage, plane: 1, format: .rg8Unorm)
        let semaphore = inflight
        commands.addCompletedHandler { _ in
            withExtendedLifetime((luma, chroma)) {}
            semaphore.signal()
        }

        if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
            if let luma, let chroma {
                drawBackground(encoder, frame: frame, luma: luma.1, chroma: chroma.1, orientation: orientation, size: size)
            }
            encoder.endEncoding()
        }
        commands.present(drawable)
        commands.commit()

        frameIndex += 1
        if frameIndex % 120 == 0, let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    private func drawBackground(_ encoder: MTLRenderCommandEncoder, frame: ARFrame, luma: MTLTexture, chroma: MTLTexture,
                                orientation: UIInterfaceOrientation, size: CGSize) {
        let t = frame.displayTransform(for: orientation, viewportSize: size).inverted()
        var viewToImage = simd_float3x3(columns: (
            SIMD3(Float(t.a), Float(t.b), 0),
            SIMD3(Float(t.c), Float(t.d), 0),
            SIMD3(Float(t.tx), Float(t.ty), 1)))
        encoder.setRenderPipelineState(backgroundPipeline)
        encoder.setVertexBytes(&viewToImage, length: MemoryLayout<simd_float3x3>.stride, index: 0)
        encoder.setFragmentTexture(luma, index: 0)
        encoder.setFragmentTexture(chroma, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> (CVMetalTexture, MTLTexture)? {
        guard let textureCache else { return nil }
        var reference: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, buffer, nil, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &reference)
        guard status == kCVReturnSuccess, let reference, let texture = CVMetalTextureGetTexture(reference) else { return nil }
        return (reference, texture)
    }
}
