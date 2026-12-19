import Observation
import AVFoundation
import Metal
import MetalKit
import UIKit

final class ClipColourStream {
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let times: [Double]
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var nextIndex = 0
    private var last: (index: Int, buffer: CVPixelBuffer)?

    init?(url: URL, times: [Double]) {
        let asset = AVURLAsset(url: url)
        guard !times.isEmpty, let track = asset.tracks(withMediaType: .video).first else { return nil }
        self.asset = asset
        self.track = track
        self.times = times
    }

    func buffer(at index: Int) -> CVPixelBuffer? {
        guard index >= 0, index < times.count else { return nil }
        if let last, last.index == index { return last.buffer }
        if reader == nil || index != nextIndex || reader?.status != .reading {
            guard restart(at: index) else { return nil }
        }
        guard let sample = output?.copyNextSampleBuffer(), let buffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
        nextIndex += 1
        last = (index, buffer)
        return buffer
    }

    private func restart(at index: Int) -> Bool {
        reader?.cancelReading()
        guard let newReader = try? AVAssetReader(asset: asset) else { return false }
        let newOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        newOutput.alwaysCopiesSampleData = false
        guard newReader.canAdd(newOutput) else { return false }
        newReader.add(newOutput)
        newReader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, times[index] - 0.003), preferredTimescale: 1000),
                                          duration: .positiveInfinity)
        guard newReader.startReading() else { return false }
        reader = newReader
        output = newOutput
        nextIndex = index
        return true
    }
}

struct ClipFrame {
    let depth: MTLTexture
    let colour: MTLTexture?
    let hold: CVMetalTexture?
    let index: Int
}

@Observable
final class ClipPlayer: @unchecked Sendable {
    private(set) var isPlaying = true
    private(set) var position = 0.0
    var showsColour = true

    let record: ScanRecord
    let index: ClipIndex
    let device: MTLDevice
    @ObservationIgnored private(set) var pivotDepth: Float = 0.6

    private let queue = DispatchQueue(label: "kestrel.clip.decode", qos: .userInitiated)
    private let lock = NSLock()
    private let handle: FileHandle
    private let colourStream: ClipColourStream?
    @ObservationIgnored private var textureCache: CVMetalTextureCache?
    @ObservationIgnored private var depthTextures: [MTLTexture] = []
    @ObservationIgnored private var nextTexture = 0
    @ObservationIgnored private var scratch: UnsafeMutablePointer<UInt16>
    @ObservationIgnored private var frame: ClipFrame?
    @ObservationIgnored private var wantedIndex = -1
    @ObservationIgnored private var shownIndex = -1
    @ObservationIgnored private var decoding = false
    @ObservationIgnored private var clock = 0.0
    @ObservationIgnored private var lastPublish = 0.0
    @ObservationIgnored private var exportDepth: [UInt16]
    @ObservationIgnored private var exportColour: CVPixelBuffer?

    init?(record: ScanRecord) {
        let folder = ScanStore.shared.folder(for: record.id)
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("index.json")),
              let index = try? JSONDecoder().decode(ClipIndex.self, from: data), !index.frames.isEmpty,
              let device = MTLCreateSystemDefaultDevice(),
              let handle = try? FileHandle(forReadingFrom: folder.appendingPathComponent("depth.bin")) else { return nil }
        let count = index.width * index.height
        var textures: [MTLTexture] = []
        for _ in 0..<4 {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Uint, width: index.width, height: index.height, mipmapped: false)
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            textures.append(texture)
        }
        self.record = record
        self.index = index
        self.device = device
        self.handle = handle
        self.depthTextures = textures
        self.scratch = UnsafeMutablePointer<UInt16>.allocate(capacity: count)
        self.exportDepth = [UInt16](repeating: 0, count: count)
        let colourURL = folder.appendingPathComponent("colour.mov")
        colourStream = FileManager.default.fileExists(atPath: colourURL.path)
            ? ClipColourStream(url: colourURL, times: index.colourTimes) : nil
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        request(0)
        queue.async { [weak self] in self?.measurePivot() }
    }

    deinit {
        scratch.deallocate()
        try? handle.close()
    }

    var duration: Double { index.duration }

    var currentFrame: ClipFrame? {
        lock.lock()
        defer { lock.unlock() }
        return frame
    }

    private func measurePivot() {
        lock.lock()
        let ready = frame != nil
        lock.unlock()
        guard ready else {
            queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.measurePivot() }
            return
        }
        let width = index.width
        let height = index.height
        var total = 0.0
        var count = 0.0
        lock.lock()
        for y in stride(from: height / 3, to: height * 2 / 3, by: 4) {
            for x in stride(from: width / 3, to: width * 2 / 3, by: 4) {
                let value = exportDepth[y * width + x]
                if value > 0 {
                    total += Double(value) * 0.001
                    count += 1
                }
            }
        }
        lock.unlock()
        if count > 0 { pivotDepth = Float(total / count) }
    }

    func togglePlaying() {
        isPlaying.toggle()
    }

    func pause() {
        isPlaying = false
    }

    func seek(to seconds: Double) {
        clock = min(max(0, seconds), duration)
        position = clock
        request(frameIndex(at: clock))
    }

    func advance(by step: Double) {
        guard isPlaying else { return }
        clock += step
        if clock >= duration { clock = 0 }
        request(frameIndex(at: clock))
        if clock - lastPublish > 0.066 || clock < lastPublish {
            lastPublish = clock
            position = clock
        }
    }

    private func frameIndex(at seconds: Double) -> Int {
        var low = 0
        var high = index.frames.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if index.frames[middle].time <= seconds { low = middle } else { high = middle - 1 }
        }
        return low
    }

    private func request(_ target: Int) {
        lock.lock()
        wantedIndex = target
        let start = !decoding && target != shownIndex
        if start { decoding = true }
        lock.unlock()
        if start { queue.async { [weak self] in self?.decodeLoop() } }
    }

    private func decodeLoop() {
        while true {
            lock.lock()
            let target = wantedIndex
            if target < 0 || target == shownIndex {
                decoding = false
                lock.unlock()
                return
            }
            lock.unlock()
            decode(target)
            lock.lock()
            shownIndex = target
            lock.unlock()
        }
    }

    private func decode(_ target: Int) {
        let info = index.frames[target]
        guard (try? handle.seek(toOffset: info.offset)) != nil,
              let data = try? handle.read(upToCount: info.length), data.count == info.length,
              ClipCodec.decompress(data, count: index.width * index.height, into: scratch) else { return }
        let texture = depthTextures[nextTexture]
        nextTexture = (nextTexture + 1) % depthTextures.count
        texture.replace(region: MTLRegionMake2D(0, 0, index.width, index.height), mipmapLevel: 0, withBytes: scratch,
                        bytesPerRow: index.width * 2)

        var colourTexture: MTLTexture?
        var hold: CVMetalTexture?
        var buffer: CVPixelBuffer?
        if info.colourIndex >= 0, let source = colourStream?.buffer(at: info.colourIndex) {
            buffer = source
            if let cache = textureCache {
                var created: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, source, nil, .bgra8Unorm,
                                                                       CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), 0, &created)
                if status == kCVReturnSuccess, let created {
                    hold = created
                    colourTexture = CVMetalTextureGetTexture(created)
                }
            }
        }
        lock.lock()
        exportDepth.withUnsafeMutableBufferPointer { destination in
            destination.baseAddress?.update(from: scratch, count: destination.count)
        }
        exportColour = buffer
        frame = ClipFrame(depth: texture, colour: colourTexture, hold: hold, index: target)
        lock.unlock()
    }

    private func points(depth: [UInt16], colour: CVPixelBuffer?, step: Int) -> ([SIMD3<Float>], [SIMD3<UInt8>]) {
        let width = index.width
        let height = index.height
        let basis = index.geometryBasis
        let imageBasis = index.imageBasis
        let fx = index.intrinsics[0], fy = index.intrinsics[1], cx = index.intrinsics[2], cy = index.intrinsics[3]
        var positions: [SIMD3<Float>] = []
        var colours: [SIMD3<UInt8>] = []
        positions.reserveCapacity(width * height / (2 * step * step))
        colours.reserveCapacity(width * height / (2 * step * step))

        var base: UnsafeMutableRawPointer?
        var colourWidth = 0
        var colourHeight = 0
        var rowBytes = 0
        if let colour {
            CVPixelBufferLockBaseAddress(colour, .readOnly)
            base = UnsafeMutableRawPointer(mutating: CVPixelBufferGetBaseAddress(colour))
            colourWidth = CVPixelBufferGetWidth(colour)
            colourHeight = CVPixelBufferGetHeight(colour)
            rowBytes = CVPixelBufferGetBytesPerRow(colour)
        }
        defer { if let colour { CVPixelBufferUnlockBaseAddress(colour, .readOnly) } }

        for y in stride(from: 1, to: height - 1, by: step) {
            for x in stride(from: 1, to: width - 1, by: step) {
                let value = depth[y * width + x]
                guard value > 0 else { continue }
                let d = Float(value) * ClipCodec.unitMetres
                let tolerance = 0.03 + 0.04 * d
                let left = Float(depth[y * width + x - 1]) * ClipCodec.unitMetres
                let right = Float(depth[y * width + x + 1]) * ClipCodec.unitMetres
                let above = Float(depth[(y - 1) * width + x]) * ClipCodec.unitMetres
                let below = Float(depth[(y + 1) * width + x]) * ClipCodec.unitMetres
                if left > 0, right > 0, abs(d - left) > tolerance, abs(d - right) > tolerance { continue }
                if above > 0, below > 0, abs(d - above) > tolerance, abs(d - below) > tolerance { continue }
                let rx = (Float(x) + 0.5 - cx) / fx * d
                let ry = (Float(y) + 0.5 - cy) / fy * d
                let ox = basis[0] * rx + basis[1] * ry
                let oy = basis[2] * rx + basis[3] * ry
                positions.append(SIMD3(ox, -oy, -d))
                var rgb = SIMD3<UInt8>(200, 200, 200)
                if let base {
                    let u = (Float(x) + 0.5) / Float(width) - 0.5
                    let v = (Float(y) + 0.5) / Float(height) - 0.5
                    let su = imageBasis[0] * u + imageBasis[1] * v + 0.5
                    let sv = imageBasis[2] * u + imageBasis[3] * v + 0.5
                    let px = min(colourWidth - 1, max(0, Int(su * Float(colourWidth))))
                    let py = min(colourHeight - 1, max(0, Int(sv * Float(colourHeight))))
                    let pixel = base.advanced(by: py * rowBytes + px * 4).assumingMemoryBound(to: UInt8.self)
                    rgb = SIMD3(pixel[2], pixel[1], pixel[0])
                }
                colours.append(rgb)
            }
        }
        return (positions, colours)
    }

    func exportPointFrames(maxSeconds: Double = 10, framesPerSecond: Double = 10, pointsPerFrame: Int = 6000) -> ClipPointFrames? {
        let handle = try? FileHandle(forReadingFrom: ScanStore.shared.folder(for: record.id).appendingPathComponent("depth.bin"))
        guard let handle else { return nil }
        defer { try? handle.close() }
        let colourURL = ScanStore.shared.folder(for: record.id).appendingPathComponent("colour.mov")
        let stream = FileManager.default.fileExists(atPath: colourURL.path)
            ? ClipColourStream(url: colourURL, times: index.colourTimes) : nil
        let span = min(index.duration, maxSeconds)
        let wanted = max(1, Int(span * framesPerSecond) + 1)
        var chosen: [Int] = []
        for k in 0..<wanted {
            let candidate = frameIndex(at: Double(k) / framesPerSecond)
            if chosen.last != candidate { chosen.append(candidate) }
        }

        let count = index.width * index.height
        var depth = [UInt16](repeating: 0, count: count)
        var result = ClipPointFrames(counts: [], positions: [], colours: [], framesPerSecond: framesPerSecond)
        var step = 1
        for (order, frame) in chosen.enumerated() {
            let info = index.frames[frame]
            guard (try? handle.seek(toOffset: info.offset)) != nil,
                  let data = try? handle.read(upToCount: info.length), data.count == info.length else { continue }
            let decoded = depth.withUnsafeMutableBufferPointer { ClipCodec.decompress(data, count: count, into: $0.baseAddress!) }
            guard decoded else { continue }
            let colour = info.colourIndex >= 0 ? stream?.buffer(at: info.colourIndex) : nil
            if order == 0 {
                let full = points(depth: depth, colour: nil, step: 1).0.count
                step = max(1, Int(ceil(sqrt(Double(full) / Double(pointsPerFrame)))))
            }
            let (positions, colours) = points(depth: depth, colour: colour, step: step)
            result.counts.append(positions.count)
            result.positions.append(contentsOf: positions)
            result.colours.append(contentsOf: colours)
        }
        return result.positions.isEmpty ? nil : result
    }
    func exportCurrentFrame(name: String) -> URL? {
        lock.lock()
        let depth = exportDepth
        let colour = exportColour
        lock.unlock()
        let (positions, colours) = points(depth: depth, colour: colour, step: 1)
        guard !positions.isEmpty else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ScanExports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent(ScanExporter.fileName(name) + "-frame.ply")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try ScanExporter.pointCloudPLY(positions: positions, colours: colours).write(to: url)
            return url
        } catch {
            return nil
        }
    }
}

final class ClipRenderer: NSObject, MTKViewDelegate {
    private static let fieldOfView: Float = 66 * .pi / 180
    private static let stride = 2

    private let player: ClipPlayer
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState
    private let placeholder: MTLTexture
    private let inflight = DispatchSemaphore(value: 3)
    private var lastTime = CACurrentMediaTime()
    private var userYaw: Float = 0
    private var userPitch: Float = 0
    private var userZoom: Float = 1
    private var yaw: Float = 0
    private var pitch: Float = 0
    private var zoom: Float = 1

    init?(view: MTKView, player: ClipPlayer) {
        let device = player.device
        guard let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "clipDotVertex"),
              let fragment = library.makeFunction(name: "clipDotFragment") else { return nil }
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearDepth = 1
        view.clearColor = MTLClearColor(red: 0.02, green: 0.03, blue: 0.05, alpha: 1)
        view.framebufferOnly = true
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.depthAttachmentPixelFormat = .depth32Float
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = view.colorPixelFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .less
        depth.isDepthWriteEnabled = true
        let placeholderDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
              let depthState = device.makeDepthStencilState(descriptor: depth),
              let placeholder = device.makeTexture(descriptor: placeholderDescriptor) else { return nil }
        self.player = player
        self.queue = queue
        self.pipeline = pipeline
        self.depthState = depthState
        self.placeholder = placeholder
        super.init()
        view.preferredFramesPerSecond = 60
        view.delegate = self
    }

    func orbit(by translation: CGSize) {
        userYaw = min(max(userYaw - Float(translation.width) * 0.006, -1.3), 1.3)
        userPitch = min(max(userPitch + Float(translation.height) * 0.006, -0.9), 0.9)
    }

    func pinch(by scale: CGFloat) {
        userZoom = min(max(userZoom * Float(scale), 0.5), 3)
    }

    func resetView() {
        userYaw = 0
        userPitch = 0
        userZoom = 1
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = Float(min(0.1, max(0.001, now - lastTime)))
        lastTime = now
        player.advance(by: Double(dt))
        let blend = 1 - exp(-dt * 12)
        yaw += (userYaw - yaw) * blend
        pitch += (userPitch - pitch) * blend
        zoom += (userZoom - zoom) * blend

        guard let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor else { return }
        inflight.wait()
        guard let commands = queue.makeCommandBuffer() else {
            inflight.signal()
            return
        }
        let semaphore = inflight
        let hold = player.currentFrame
        commands.addCompletedHandler { _ in
            _ = hold
            semaphore.signal()
        }
        if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
            if let hold { draw(hold, encoder: encoder, size: view.drawableSize, scale: Float(view.contentScaleFactor)) }
            encoder.endEncoding()
        }
        commands.present(drawable)
        commands.commit()
    }

    private func draw(_ frame: ClipFrame, encoder: MTLRenderCommandEncoder, size: CGSize, scale: Float) {
        let index = player.index
        let focal = zoom / tan(Self.fieldOfView / 2)
        let columns = (index.width + Self.stride - 1) / Self.stride
        let rows = (index.height + Self.stride - 1) / Self.stride
        let spacing = Float(Self.stride) / max(index.intrinsics[0], 1) * focal * Float(size.height) / 2
        let colour = player.showsColour && frame.colour != nil
        let stops = NightVisionSettings.palette.stops
        var uniforms = ClipUniforms(
            grid: SIMD4(UInt32(index.width), UInt32(index.height), UInt32(Self.stride), UInt32(columns)),
            intrinsics: SIMD4(index.intrinsics[0], index.intrinsics[1], index.intrinsics[2], index.intrinsics[3]),
            basis: SIMD4(index.geometryBasis[0], index.geometryBasis[1], index.geometryBasis[2], index.geometryBasis[3]),
            imageBasis: SIMD4(index.imageBasis[0], index.imageBasis[1], index.imageBasis[2], index.imageBasis[3]),
            view: SIMD4(Float(size.width), Float(size.height), focal, scale),
            trig: SIMD4(cos(yaw), sin(yaw), cos(pitch), sin(pitch)),
            look: SIMD4(player.pivotDepth, index.displayMirrored ? 1 : 0, colour ? 1 : 0, max(1.6, spacing / max(scale, 1) * 1.15)),
            range: SIMD4(0.25, 3, 0, 0),
            palette0: stops[0], palette1: stops[1], palette2: stops[2], palette3: stops[3])
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depthState)
        encoder.setVertexTexture(frame.depth, index: 0)
        encoder.setVertexTexture(frame.colour ?? placeholder, index: 1)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ClipUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: columns * rows)
    }
}

struct ClipUniforms {
    var grid: SIMD4<UInt32>
    var intrinsics: SIMD4<Float>
    var basis: SIMD4<Float>
    var imageBasis: SIMD4<Float>
    var view: SIMD4<Float>
    var trig: SIMD4<Float>
    var look: SIMD4<Float>
    var range: SIMD4<Float>
    var palette0: SIMD4<Float>
    var palette1: SIMD4<Float>
    var palette2: SIMD4<Float>
    var palette3: SIMD4<Float>
}
