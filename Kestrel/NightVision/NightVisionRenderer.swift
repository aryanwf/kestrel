import MetalKit
import CoreMotion
import QuartzCore

struct SimUniforms {
    var grid: SIMD4<UInt32>
    var timing: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var basis: SIMD4<Float>
    var depthSize: SIMD4<UInt32>
}

struct DotUniforms {
    var grid: SIMD4<UInt32>
    var depthSize: SIMD4<Float>
    var intrinsics: SIMD4<Float>
    var basis: SIMD4<Float>
    var range: SIMD4<Float>
    var view: SIMD4<Float>
    var trig: SIMD4<Float>
    var pivot: SIMD4<Float>
    var palette0: SIMD4<Float>
    var palette1: SIMD4<Float>
    var palette2: SIMD4<Float>
    var palette3: SIMD4<Float>
}

struct RenderUniforms {
    var view: SIMD4<Float>
    var scene: SIMD4<Float>
    var trig: SIMD4<Float>
    var counts: SIMD4<UInt32>
    var params: SIMD4<Float>
    var palette0: SIMD4<Float>
    var palette1: SIMD4<Float>
    var palette2: SIMD4<Float>
    var palette3: SIMD4<Float>
}

struct ProjectedCluster: Equatable, Identifiable {
    var id: Int
    var rect: CGRect
    var depth: Float
    var imageRect: CGRect
}

final class NightVisionRenderer: NSObject, @unchecked Sendable, MTKViewDelegate {
    static let maxParticles = 60_000
    private static let particleStride = 48
    private static let pivotMetres: Float = 1.5
    private static let fieldOfView: Float = 66 * .pi / 180

    var onProjected: (@MainActor ([ProjectedCluster]) -> Void)?
    var scan: ScanSession?
    var stabiliser: StabilisedView?

    private let engine: NightVisionEngine
    private weak var view: MTKView?
    private let queue: MTLCommandQueue
    private let simulation: MTLComputePipelineState
    private let spritePipeline: MTLRenderPipelineState
    private let dotPipeline: MTLRenderPipelineState
    private let dustDepthState: MTLDepthStencilState
    private let dotDepthState: MTLDepthStencilState
    private let particleBuffer: MTLBuffer
    private let placeholderBuffer: MTLBuffer
    private let inflight = DispatchSemaphore(value: 3)
    private let motion = CMMotionManager()

    private var lastTime = CACurrentMediaTime()
    private var clock: Float = 0
    private var lastProjection = 0.0

    private var density = NightVisionSettings.density
    private var style = NightVisionSettings.style
    private var palette = NightVisionSettings.palette
    private var stabilised = NightVisionSettings.stabilised
    private var thermal = ProcessInfo.processInfo.thermalState

    private var userYaw: Float = 0
    private var userPitch: Float = 0
    private var userZoom: Float = 1
    private var yaw: Float = 0
    private var pitch: Float = 0
    private var zoom: Float = 1
    private var parallaxYaw: Float = 0
    private var parallaxPitch: Float = 0
    private var motionReference: CMAttitude?
    private var motionBaseline = SIMD2<Float>(0, 0)
    private var aspect: Float = 0.5
    private var observers: [NSObjectProtocol] = []
    private var settingsObservation: SettingsObservation?

    init?(view: MTKView, engine: NightVisionEngine) {
        guard let queue = engine.device.makeCommandQueue(),
              let library = engine.device.makeDefaultLibrary(),
              let simFunction = library.makeFunction(name: "updateParticles"),
              let simulation = try? engine.device.makeComputePipelineState(function: simFunction),
              let spriteVertex = library.makeFunction(name: "particleVertex"),
              let spriteFragment = library.makeFunction(name: "spriteFragment"),
              let dotVertex = library.makeFunction(name: "dotVertex"),
              let dotFragment = library.makeFunction(name: "dotFragment"),
              let particleBuffer = engine.device.makeBuffer(length: Self.maxParticles * Self.particleStride, options: .storageModeShared),
              let placeholder = engine.device.makeBuffer(length: 64, options: .storageModeShared)
        else { return nil }

        func pipeline(_ vertex: MTLFunction, _ fragment: MTLFunction, premultiplied: Bool) -> MTLRenderPipelineState? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.depthAttachmentPixelFormat = .depth32Float
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = view.colorPixelFormat
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = premultiplied ? .one : .sourceAlpha
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? engine.device.makeRenderPipelineState(descriptor: descriptor)
        }

        func depthState(_ compare: MTLCompareFunction, write: Bool) -> MTLDepthStencilState? {
            let descriptor = MTLDepthStencilDescriptor()
            descriptor.depthCompareFunction = compare
            descriptor.isDepthWriteEnabled = write
            return engine.device.makeDepthStencilState(descriptor: descriptor)
        }

        guard let spritePipeline = pipeline(spriteVertex, spriteFragment, premultiplied: true),
              let dotPipeline = pipeline(dotVertex, dotFragment, premultiplied: false),
              let dustDepthState = depthState(.always, write: false),
              let dotDepthState = depthState(.less, write: true) else { return nil }

        memset(particleBuffer.contents(), 0, particleBuffer.length)
        self.engine = engine
        self.view = view
        self.queue = queue
        self.simulation = simulation
        self.spritePipeline = spritePipeline
        self.dotPipeline = dotPipeline
        self.dustDepthState = dustDepthState
        self.dotDepthState = dotDepthState
        self.particleBuffer = particleBuffer
        self.placeholderBuffer = placeholder
        super.init()

        view.device = engine.device
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearDepth = 1
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isOpaque = true
        view.delegate = self
        applyFrameRate()

        observers.append(NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.thermal = ProcessInfo.processInfo.thermalState
            self?.applyFrameRate()
        })
        settingsObservation = SettingsStore.standard.observeOnMain(
            [NightVisionKey.nightDensity, NightVisionKey.nightStyle, NightVisionKey.nightPalette, NightVisionKey.nightStabilised]
        ) { [weak self] in
            self?.density = NightVisionSettings.density
            self?.style = NightVisionSettings.style
            self?.palette = NightVisionSettings.palette
            self?.stabilised = NightVisionSettings.stabilised
        }
        startMotion()
    }

    deinit {
        motion.stopDeviceMotionUpdates()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func orbit(by translation: CGSize) {
        userYaw = min(max(userYaw - Float(translation.width) * 0.004, -0.7), 0.7)
        userPitch = min(max(userPitch + Float(translation.height) * 0.004, -0.5), 0.5)
    }

    func pinch(by scale: CGFloat) {
        userZoom = min(max(userZoom * Float(scale), 0.7), 2.5)
    }

    func resetView() {
        userYaw = 0
        userPitch = 0
        userZoom = 1
    }

    private var effectiveDensity: NightDensity {
        switch thermal {
        case .nominal, .fair: return density
        case .serious: return density.reduced
        default: return .low
        }
    }

    private func applyFrameRate() {
        switch thermal {
        case .nominal: view?.preferredFramesPerSecond = 120
        case .fair: view?.preferredFramesPerSecond = 90
        case .serious: view?.preferredFramesPerSecond = 60
        default: view?.preferredFramesPerSecond = 40
        }
    }

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 60
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data else { return }
            self.consume(data.attitude)
        }
    }

    private func consume(_ attitude: CMAttitude) {
        guard let reference = motionReference else {
            motionReference = attitude.copy() as? CMAttitude
            return
        }
        attitude.multiply(byInverseOf: reference)
        let horizontal = Float(attitude.roll)
        let vertical = Float(attitude.pitch)
        if abs(horizontal) > 0.8 || abs(vertical) > 0.8 {
            motionReference = nil
            motionBaseline = .zero
            return
        }
        motionBaseline += (SIMD2(horizontal, vertical) - motionBaseline) * 0.02
        let offset = SIMD2(horizontal, vertical) - motionBaseline
        parallaxYaw = min(max(-offset.x * 1.2, -0.12), 0.12)
        parallaxPitch = min(max(offset.y * 1.2, -0.12), 0.12)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = Float(min(0.05, max(0.001, now - lastTime)))
        lastTime = now
        clock += dt
        if clock > 3600 { clock -= 3600 }

        guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor else { return }
        inflight.wait()
        guard let commands = queue.makeCommandBuffer() else {
            inflight.signal()
            return
        }
        let semaphore = inflight
        commands.addCompletedHandler { _ in semaphore.signal() }

        let snapshot = engine.snapshot()
        let blend = 1 - exp(-dt * 10)
        yaw += (userYaw + parallaxYaw - yaw) * blend
        pitch += (userPitch + parallaxPitch - pitch) * blend
        zoom += (userZoom - zoom) * blend
        let size = view.drawableSize
        aspect = size.height > 0 ? Float(size.width / size.height) : 0.5

        let sensor = snapshot?.sensor ?? .trueDepth
        let live = snapshot.map { now - $0.arrival < 1.0 } ?? false
        let usable = live ? snapshot : nil
        let focal = zoom / tan(Self.fieldOfView / 2)
        let stops = palette.stops
        let scale = Float(view.contentScaleFactor)
        let activeStyle = style
        let grid = effectiveDensity.grid
        let particleCount = min(grid.width * grid.height, Self.maxParticles)

        scan?.encodeFrame(into: commands)
        let scanning = scan?.isScanning ?? false
        stabiliser?.update(enabled: stabilised && activeStyle == .clean && !scanning, rearCamera: sensor == .lidar)
        stabiliser?.encodeFrame(into: commands)
        let stabilising = stabiliser?.isRunning ?? false

        if activeStyle == .dust {
            simulate(commands, snapshot: usable, sensor: sensor, grid: grid, count: particleCount, dt: dt)
        }

        if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
            switch activeStyle {
            case .clean:
                if let usable {
                    drawDots(encoder, snapshot: usable, size: size, focal: focal, stops: stops, scale: scale, now: now,
                             brightness: scanning ? 0.3 : 1, hideCloserThan: stabilising ? StabilisedView.hideLiveBelow : 0)
                }
            case .dust:
                drawDust(encoder, sensor: sensor, grid: grid, count: particleCount, size: size, focal: focal,
                         stops: stops, scale: scale)
            }
            scan?.drawPreview(encoder, size: size, focal: focal, scale: scale, yaw: yaw, pitch: pitch)
            if stabilising {
                stabiliser?.draw(encoder, size: size, focal: focal, scale: scale, yaw: yaw, pitch: pitch, stops: stops,
                                 colourRange: sensor.colourRangeMetres, pivot: Self.pivotMetres)
            }
            encoder.endEncoding()
        }
        commands.present(drawable)
        commands.commit()

        if now - lastProjection >= 0.05 {
            lastProjection = now
            publishProjection(focal: focal)
        }
    }

    private func simulate(_ commands: MTLCommandBuffer, snapshot: DepthSnapshot?, sensor: DepthSensor,
                          grid: (width: Int, height: Int), count: Int, dt: Float) {
        guard let compute = commands.makeComputeCommandEncoder() else { return }
        var sim = SimUniforms(
            grid: SIMD4(UInt32(grid.width), UInt32(grid.height), UInt32(count), snapshot == nil ? 0 : 1),
            timing: SIMD4(dt, clock, sensor.minRangeMetres, sensor.maxRangeMetres),
            intrinsics: snapshot?.intrinsics ?? .zero,
            basis: snapshot?.basis ?? SIMD4(1, 0, 0, 1),
            depthSize: SIMD4(UInt32(snapshot?.width ?? 1), UInt32(snapshot?.height ?? 1),
                             UInt32(DepthFilter.width), UInt32(DepthFilter.height)))
        compute.setComputePipelineState(simulation)
        compute.setBuffer(particleBuffer, offset: 0, index: 0)
        compute.setBytes(&sim, length: MemoryLayout<SimUniforms>.stride, index: 1)
        compute.setBuffer(snapshot?.current ?? placeholderBuffer, offset: 0, index: 2)
        let width = min(256, simulation.maxTotalThreadsPerThreadgroup)
        compute.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
        compute.endEncoding()
    }

    private func drawDust(_ encoder: MTLRenderCommandEncoder, sensor: DepthSensor, grid: (width: Int, height: Int),
                          count: Int, size: CGSize, focal: Float, stops: [SIMD4<Float>], scale: Float) {
        let sizePoints = 1.3 * pow(280 / Float(grid.width), 0.6)
        var uniforms = RenderUniforms(
            view: SIMD4(Float(size.width), Float(size.height), focal, scale),
            scene: SIMD4(Self.pivotMetres, clock, 0.6, sizePoints),
            trig: SIMD4(cos(yaw), sin(yaw), cos(pitch), sin(pitch)),
            counts: SIMD4(UInt32(count), 0, 0, 0),
            params: SIMD4(sensor.colourRangeMetres.x, sensor.colourRangeMetres.y, 0, 0),
            palette0: stops[0], palette1: stops[1], palette2: stops[2], palette3: stops[3])
        encoder.setRenderPipelineState(spritePipeline)
        encoder.setDepthStencilState(dustDepthState)
        encoder.setVertexBuffer(particleBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count * 2)
    }

    private func drawDots(_ encoder: MTLRenderCommandEncoder, snapshot: DepthSnapshot, size: CGSize, focal: Float,
                          stops: [SIMD4<Float>], scale: Float, now: Double, brightness: Float, hideCloserThan: Float) {
        let stride = effectiveDensity.dotStride
        let columns = (DepthFilter.width + stride - 1) / stride
        let rows = (DepthFilter.height + stride - 1) / stride
        let blend = Float(min(1, max(0, (now - snapshot.arrival) / max(snapshot.interval, 0.001))))
        let spacingPixels = Float(stride) * Float(snapshot.width) / Float(DepthFilter.width) / max(snapshot.intrinsics.x, 1)
            * focal * Float(size.height) / 2
        var uniforms = DotUniforms(
            grid: SIMD4(UInt32(DepthFilter.width), UInt32(DepthFilter.height), UInt32(stride), UInt32(columns)),
            depthSize: SIMD4(Float(snapshot.width), Float(snapshot.height), blend, spacingPixels / max(scale, 1)),
            intrinsics: snapshot.intrinsics,
            basis: snapshot.basis,
            range: SIMD4(snapshot.sensor.colourRangeMetres.x, snapshot.sensor.colourRangeMetres.y,
                         snapshot.sensor.minRangeMetres, snapshot.sensor.maxRangeMetres),
            view: SIMD4(Float(size.width), Float(size.height), focal, scale),
            trig: SIMD4(cos(yaw), sin(yaw), cos(pitch), sin(pitch)),
            pivot: SIMD4(Self.pivotMetres, brightness, hideCloserThan, 0),
            palette0: stops[0], palette1: stops[1], palette2: stops[2], palette3: stops[3])
        encoder.setRenderPipelineState(dotPipeline)
        encoder.setDepthStencilState(dotDepthState)
        encoder.setVertexBuffer(snapshot.current, offset: 0, index: 0)
        encoder.setVertexBuffer(snapshot.previous ?? snapshot.current, offset: 0, index: 1)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<DotUniforms>.stride, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: columns * rows)
    }

    private func publishProjection(focal: Float) {
        guard let onProjected else { return }
        var projected: [ProjectedCluster] = []
        for cluster in engine.clusters() {
            let z = cluster.depth
            guard let low = project(SIMD3(cluster.bounds.x, cluster.bounds.y, z), focal: focal),
                  let high = project(SIMD3(cluster.bounds.z, cluster.bounds.w, z), focal: focal) else { continue }
            let rect = CGRect(x: min(low.x, high.x), y: min(low.y, high.y),
                              width: abs(high.x - low.x), height: abs(high.y - low.y))
            let image = cluster.imageRect
            projected.append(ProjectedCluster(id: cluster.id, rect: rect, depth: z,
                                              imageRect: CGRect(x: CGFloat(image.x), y: CGFloat(image.y),
                                                                width: CGFloat(image.z - image.x), height: CGFloat(image.w - image.y))))
        }
        DispatchQueue.main.async { onProjected(projected) }
    }

    private func project(_ point: SIMD3<Float>, focal: Float) -> CGPoint? {
        let q = point - SIMD3(0, 0, Self.pivotMetres)
        let cy = cos(yaw), sy = sin(yaw), cp = cos(pitch), sp = sin(pitch)
        var r = SIMD3(cy * q.x + sy * q.z, q.y, -sy * q.x + cy * q.z)
        r = SIMD3(r.x, cp * r.y - sp * r.z, sp * r.y + cp * r.z)
        r.z += Self.pivotMetres
        guard r.z > 0.08 else { return nil }
        let nx = r.x * focal / aspect / r.z
        let ny = -r.y * focal / r.z
        return CGPoint(x: CGFloat((nx + 1) / 2), y: CGFloat((1 - ny) / 2))
    }
}
