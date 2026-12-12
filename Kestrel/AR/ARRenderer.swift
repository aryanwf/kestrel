import ARKit
import MetalKit
import QuartzCore
import simd
import UIKit

final class ARRenderer: NSObject, MTKViewDelegate {
    private let session: ARSession
    private let world: ARWorldState
    private let scene: ARScene
    private let queue: MTLCommandQueue
    private let backgroundPipeline: MTLRenderPipelineState
    private let dustPipeline: MTLRenderPipelineState
    private let planePipeline: MTLRenderPipelineState
    private let inflight = DispatchSemaphore(value: 3)
    private var textureCache: CVMetalTextureCache?
    private var frameIndex = 0
    private var palette = NightVisionSettings.palette.stops
    private var thermal = ProcessInfo.processInfo.thermalState
    private var draws: [ARPlaneDraw] = []
    private var observer: NSObjectProtocol?
    private var pulseStart = -100.0
    private var pulseOrigin = SIMD3<Float>(0, 0, 0)

    private static let pulseSeconds = 1.5
    private static let pulseReach: Float = 12

    init?(view: MTKView, model: ARModel) {
        guard let scene = model.scene,
              let queue = scene.device.makeCommandQueue(),
              let library = scene.device.makeDefaultLibrary(),
              let backgroundVertex = library.makeFunction(name: "arBackgroundVertex"),
              let backgroundFragment = library.makeFunction(name: "arBackgroundFragment"),
              let dustVertex = library.makeFunction(name: "arDustVertex"),
              let dotFragment = library.makeFunction(name: "arDotFragment"),
              let planeVertex = library.makeFunction(name: "arPlaneVertex"),
              let planeFragment = library.makeFunction(name: "arPlaneFragment") else { return nil }
        let device = scene.device

        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isOpaque = true
        view.preferredFramesPerSecond = 60

        func pipeline(_ vertex: MTLFunction, _ fragment: MTLFunction, blended: Bool) -> MTLRenderPipelineState? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = view.colorPixelFormat
            if blended {
                attachment.isBlendingEnabled = true
                attachment.rgbBlendOperation = .add
                attachment.alphaBlendOperation = .add
                attachment.sourceRGBBlendFactor = .sourceAlpha
                attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        guard let background = pipeline(backgroundVertex, backgroundFragment, blended: false),
              let dust = pipeline(dustVertex, dotFragment, blended: true),
              let planes = pipeline(planeVertex, planeFragment, blended: true) else { return nil }

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)

        session = model.controller.session
        world = model.world
        self.scene = scene
        self.queue = queue
        backgroundPipeline = background
        dustPipeline = dust
        planePipeline = planes
        textureCache = cache
        super.init()
        draws.reserveCapacity(ARPlaneStore.maxPlanes)
        view.delegate = self
        observer = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.thermal = ProcessInfo.processInfo.thermalState
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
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
        let now = CACurrentMediaTime()
        let effects = world.effects
        if frameIndex % 30 == 0 { palette = NightVisionSettings.palette.stops }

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
            if !(effects.dotsOnly && effects.dustMap), let luma, let chroma {
                drawBackground(encoder, frame: frame, luma: luma.1, chroma: chroma.1, orientation: orientation, size: size)
            }
            let strength = Float(effects.intensity) * Float(world.worldBlend(now: now)) * thermalScale
            if (effects.dustMap || effects.grid), strength > 0.01 {
                updatePulse(effects, now: now, camera: frame.camera.transform.columns.3)
                var uniforms = makeUniforms(frame: frame, orientation: orientation, size: size, drawable: view.drawableSize,
                                            now: now, strength: strength, view: view, effects: effects)
                drawPlanes(encoder, uniforms: &uniforms)
                if effects.dustMap { drawDust(encoder, uniforms: &uniforms) }
            }
            encoder.endEncoding()
        }
        commands.present(drawable)
        commands.commit()

        frameIndex += 1
        if frameIndex % 120 == 0, let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    private var thermalScale: Float {
        switch thermal {
        case .nominal, .fair: return 1
        case .serious: return 0.7
        default: return 0
        }
    }

    private func updatePulse(_ effects: AREffects, now: Double, camera: SIMD4<Float>) {
        let requested = world.takePulse()
        let due = effects.autoPulse && now - pulseStart > effects.pulseInterval
        guard requested || due else { return }
        pulseStart = now
        pulseOrigin = SIMD3(camera.x, camera.y, camera.z)
    }

    private func pulseValues(now: Double) -> (origin: SIMD3<Float>, radius: Float, strength: Float) {
        let progress = Float((now - pulseStart) / Self.pulseSeconds)
        guard progress >= 0, progress < 1 else { return (pulseOrigin, 0, 0) }
        let eased = 1 - pow(1 - progress, 2.2)
        return (pulseOrigin, Self.pulseReach * eased, pow(1 - progress, 1.4) * 0.9)
    }

    private func makeUniforms(frame: ARFrame, orientation: UIInterfaceOrientation, size: CGSize, drawable: CGSize,
                              now: Double, strength: Float, view: MTKView, effects: AREffects) -> ARUniforms {
        let camera = frame.camera
        let projection = camera.projectionMatrix(for: orientation, viewportSize: size, zNear: 0.05, zFar: 200)
        let position = camera.transform.columns.3
        var flags: Float = 0
        let cool = thermal == .nominal || thermal == .fair
        if !cool { flags += AREffectFlag.decimate }
        if cool, effects.dustMap { flags += AREffectFlag.planeDots }
        if effects.grid { flags += AREffectFlag.grid }
        let pulse = pulseValues(now: now)

        var uniforms = ARUniforms()
        uniforms.viewProjection = projection * camera.viewMatrix(for: orientation)
        uniforms.camera = SIMD4(position.x, position.y, position.z, scene.dust.time(at: now))
        uniforms.view = SIMD4(Float(drawable.width), Float(drawable.height), Float(view.contentScaleFactor), strength)
        uniforms.range = SIMD4(0.4, 6, 2.4, flags)
        uniforms.pulse = SIMD4(pulse.origin.x, pulse.origin.y, pulse.origin.z, pulse.radius)
        uniforms.pulseShape = SIMD4(0.9, pulse.strength, 0, 0)
        uniforms.palette0 = palette[0]
        uniforms.palette1 = palette[1]
        uniforms.palette2 = palette[2]
        uniforms.palette3 = palette[3]
        return uniforms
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

    private func drawPlanes(_ encoder: MTLRenderCommandEncoder, uniforms: inout ARUniforms) {
        scene.planes.collect(into: &draws)
        guard !draws.isEmpty else { return }
        encoder.setRenderPipelineState(planePipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ARUniforms>.stride, index: 2)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ARUniforms>.stride, index: 1)
        for draw in draws {
            var plane = ARPlaneUniforms(model: draw.model, info: SIMD4(draw.centre.x, draw.centre.y, draw.birth, draw.vertical))
            encoder.setVertexBuffer(scene.planes.buffer, offset: draw.offset * MemoryLayout<ARPlaneVertex>.stride, index: 0)
            encoder.setVertexBytes(&plane, length: MemoryLayout<ARPlaneUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&plane, length: MemoryLayout<ARPlaneUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: draw.vertexCount)
        }
    }

    private func drawDust(_ encoder: MTLRenderCommandEncoder, uniforms: inout ARUniforms) {
        let count = scene.dust.highWater
        guard count > 0 else { return }
        encoder.setRenderPipelineState(dustPipeline)
        encoder.setVertexBuffer(scene.dust.buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ARUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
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
