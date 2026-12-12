import ImageIO
import Metal
import UIKit
import simd

struct ScanTexturedModel {
    var mesh: ScanMesh
    var jpeg: Data
}

enum ScanTexturing {
    static let minimumKeyframes = 3

    static var atlasSize: Int {
        ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? 2048 : 4096
    }

    static func build(mesh: ScanMesh, set: ScanKeyframeSet, progress: @escaping (Double) -> Void) -> ScanTexturedModel? {
        guard set.keyframes.count >= minimumKeyframes, let device = MTLCreateSystemDefaultDevice(),
              let builder = ScanTextureBuilder(device: device) else { return nil }
        return builder.build(mesh: mesh, set: set, atlasSize: atlasSize, progress: progress)
    }
}

final class ScanTextureBuilder {
    private static let seamLimit = 90_000
    private static let jpegQuality: CGFloat = 0.9

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let raster: MTLComputePipelineState
    private let score: MTLComputePipelineState
    private let seams: MTLComputePipelineState
    private let bake: MTLComputePipelineState
    private let rasterUV: MTLComputePipelineState

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary() else { return nil }
        func make(_ name: String) -> MTLComputePipelineState? {
            guard let function = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: function)
        }
        guard let raster = make("scanTextureRaster"), let score = make("scanTextureScore"), let seams = make("scanTextureSeams"),
              let bake = make("scanTextureBake"), let rasterUV = make("scanTextureRasterUV") else { return nil }
        self.device = device
        self.queue = queue
        self.raster = raster
        self.score = score
        self.seams = seams
        self.bake = bake
        self.rasterUV = rasterUV
    }

    func build(mesh: ScanMesh, set: ScanKeyframeSet, atlasSize: Int, progress: (Double) -> Void) -> ScanTexturedModel? {
        let started = CACurrentMediaTime()
        guard let first = set.keyframes.first else { return nil }
        let frames = set.keyframes.filter { $0.imageSize == first.imageSize }
        let triangleCount = mesh.triangleCount
        guard frames.count >= ScanTexturing.minimumKeyframes, triangleCount > 0 else { return nil }
        let viewCount = frames.count
        let views = makeViews(frames, volumeToModel: set.volumeToModel)
        progress(0)

        let normals = scoringNormals(mesh)
        guard let positionBuffer = floatBuffer(mesh.positions.flatMap { [$0.x, $0.y, $0.z] }),
              let normalBuffer = floatBuffer(normals.flatMap { [$0.x, $0.y, $0.z] }),
              let indexBuffer = device.makeBuffer(bytes: mesh.indices, length: mesh.indices.count * 4, options: .storageModeShared),
              let scoreBuffer = device.makeBuffer(length: triangleCount * viewCount * 4, options: .storageModeShared) else { return nil }
        guard scoreViews(views, triangleCount: triangleCount, positions: positionBuffer, normals: normalBuffer, indices: indexBuffer,
                         scores: scoreBuffer, progress: { progress($0 * 0.5) }) else { return nil }

        let scores = scoreBuffer.contents().bindMemory(to: Float.self, capacity: triangleCount * viewCount)
        let neighbours = ScanTextureGeometry.neighbours(indices: mesh.indices)
        var labels = ScanTextureGeometry.smoothLabels(scores: scores, triangleCount: triangleCount, viewCount: viewCount, neighbours: neighbours)
        ScanTextureGeometry.absorbSmallRegions(labels: &labels, neighbours: neighbours, scores: scores, viewCount: viewCount)
        let seen = labels.filter { $0 >= 0 }.count
        progress(0.55)

        guard let photos = makePhotoArray(frames, progress: { progress(0.55 + $0 * 0.15) }) else { return nil }
        let seamSet = ScanTextureGeometry.seamSamples(mesh: mesh, labels: labels, neighbours: neighbours, limit: Self.seamLimit)
        let gains = measureGains(seamSet: seamSet, views: views, photos: photos)
        progress(0.75)

        guard let layout = ScanTextureGeometry.layout(mesh: mesh, labels: labels, neighbours: neighbours, views: views, atlas: atlasSize) else {
            ScanLog.shared.add("texture layout failed")
            return nil
        }
        guard let atlas = bakeAtlas(mesh: mesh, labels: labels, layout: layout, views: views, gains: gains, photos: photos,
                                    indices: indexBuffer, positions: positionBuffer, atlasSize: atlasSize,
                                    progress: { progress(0.75 + $0 * 0.2) }),
              let jpeg = encode(atlas, size: atlasSize) else { return nil }
        progress(0.97)

        let textured = texturedMesh(mesh, layout: layout, atlasSize: atlasSize)
        progress(1)
        ScanLog.shared.add(String(format: "texture %d views seen %d%% charts %d atlas %d %.1fs %dKB", viewCount,
                                  seen * 100 / max(triangleCount, 1), layout.charts.count, atlasSize,
                                  CACurrentMediaTime() - started, jpeg.count / 1024))
        return ScanTexturedModel(mesh: textured, jpeg: jpeg)
    }

    private func floatBuffer(_ values: [Float]) -> MTLBuffer? {
        device.makeBuffer(bytes: values, length: values.count * 4, options: .storageModeShared)
    }

    private func makeViews(_ frames: [ScanKeyframe], volumeToModel: simd_float4x4) -> [ScanTextureView] {
        let modelToVolume = volumeToModel.inverse
        let sharpest = max(frames.map(\.sharpness).max() ?? 1, 1e-6)
        return frames.map { frame in
            let worldToCam = frame.volumeToCamera * modelToVolume
            let inverse = worldToCam.inverse
            let weight = min(1, max(0.35, frame.sharpness / sharpest))
            let rasterSize = SIMD2<Float>((frame.imageSize.x / 2).rounded(), (frame.imageSize.y / 2).rounded())
            return ScanTextureView(
                worldToCam: worldToCam, intrinsics: frame.intrinsics, basis: frame.basis, imageBasis: frame.imageBasis,
                sizes: SIMD4(frame.depthSize.x, frame.depthSize.y, frame.imageSize.x, frame.imageSize.y),
                position: SIMD4(inverse.columns.3.x, inverse.columns.3.y, inverse.columns.3.z, weight),
                raster: SIMD4(rasterSize.x, rasterSize.y, 0, 0))
        }
    }

    private func scoringNormals(_ mesh: ScanMesh) -> [SIMD3<Float>] {
        let box = mesh.bounds
        let middle = (box.low + box.high) / 2
        var alignment: Float = 0
        for i in 0..<mesh.vertexCount { alignment += simd_dot(mesh.normals[i], mesh.positions[i] - middle) }
        return alignment < 0 ? mesh.normals.map { -$0 } : mesh.normals
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, count: Int) {
        encoder.setComputePipelineState(pipeline)
        let width = min(pipeline.maxTotalThreadsPerThreadgroup, 256)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
    }

    private func scoreViews(_ views: [ScanTextureView], triangleCount: Int, positions: MTLBuffer, normals: MTLBuffer, indices: MTLBuffer,
                            scores: MTLBuffer, progress: (Double) -> Void) -> Bool {
        let largest = views.map { Int($0.raster.x * $0.raster.y) }.max() ?? 0
        guard let depthMap = device.makeBuffer(length: max(largest, 1) * 4, options: .storageModePrivate) else { return false }
        for (index, view) in views.enumerated() {
            guard let commands = queue.makeCommandBuffer() else { return false }
            if let blit = commands.makeBlitCommandEncoder() {
                blit.fill(buffer: depthMap, range: 0..<depthMap.length, value: 0x7F)
                blit.endEncoding()
            }
            guard let encoder = commands.makeComputeCommandEncoder() else { return false }
            var parameters = view
            var count = UInt32(triangleCount)
            var layout = SIMD3<UInt32>(UInt32(triangleCount), UInt32(views.count), UInt32(index))
            encoder.setComputePipelineState(raster)
            encoder.setBuffer(positions, offset: 0, index: 0)
            encoder.setBuffer(indices, offset: 0, index: 1)
            encoder.setBuffer(depthMap, offset: 0, index: 2)
            encoder.setBytes(&parameters, length: MemoryLayout<ScanTextureView>.stride, index: 3)
            encoder.setBytes(&count, length: 4, index: 4)
            dispatch(encoder, raster, count: triangleCount)
            encoder.setComputePipelineState(score)
            encoder.setBuffer(positions, offset: 0, index: 0)
            encoder.setBuffer(normals, offset: 0, index: 1)
            encoder.setBuffer(indices, offset: 0, index: 2)
            encoder.setBuffer(depthMap, offset: 0, index: 3)
            encoder.setBuffer(scores, offset: 0, index: 4)
            encoder.setBytes(&parameters, length: MemoryLayout<ScanTextureView>.stride, index: 5)
            encoder.setBytes(&layout, length: MemoryLayout<SIMD3<UInt32>>.stride, index: 6)
            dispatch(encoder, score, count: triangleCount)
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            progress(Double(index + 1) / Double(views.count))
        }
        return true
    }

    private func makePhotoArray(_ frames: [ScanKeyframe], progress: (Double) -> Void) -> MTLTexture? {
        let width = Int(frames[0].imageSize.x)
        let height = Int(frames[0].imageSize.y)
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = .bgra8Unorm
        descriptor.width = width
        descriptor.height = height
        descriptor.arrayLength = frames.count
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmap = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        for (slice, frame) in frames.enumerated() {
            guard let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space, bitmapInfo: bitmap) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, slice: slice, withBytes: pixels,
                            bytesPerRow: width * 4, bytesPerImage: width * height * 4)
            progress(Double(slice + 1) / Double(frames.count))
        }
        return texture
    }

    private func measureGains(seamSet: (positions: [SIMD4<Float>], pairs: [SIMD2<Int32>]), views: [ScanTextureView],
                              photos: MTLTexture) -> [SIMD4<Float>] {
        let identity = [SIMD4<Float>](repeating: SIMD4(1, 1, 1, 1), count: views.count)
        let count = seamSet.positions.count
        guard count > 0,
              let positionBuffer = device.makeBuffer(bytes: seamSet.positions, length: count * 16, options: .storageModeShared),
              let labelBuffer = device.makeBuffer(bytes: seamSet.pairs, length: count * 8, options: .storageModeShared),
              let viewBuffer = device.makeBuffer(bytes: views, length: views.count * MemoryLayout<ScanTextureView>.stride, options: .storageModeShared),
              let colourBuffer = device.makeBuffer(length: count * 2 * 16, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return identity }
        var total = UInt32(count)
        encoder.setBuffer(positionBuffer, offset: 0, index: 0)
        encoder.setBuffer(labelBuffer, offset: 0, index: 1)
        encoder.setBuffer(viewBuffer, offset: 0, index: 2)
        encoder.setBuffer(colourBuffer, offset: 0, index: 3)
        encoder.setBytes(&total, length: 4, index: 4)
        encoder.setTexture(photos, index: 0)
        dispatch(encoder, seams, count: count)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        let colours = Array(UnsafeBufferPointer(start: colourBuffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count * 2),
                                                count: count * 2))
        let gains = ScanTextureGeometry.solveGains(colours: colours, pairs: seamSet.pairs, viewCount: views.count)
        let spread = gains.map { max($0.x, $0.y, $0.z) / max(min($0.x, $0.y, $0.z), 1e-3) }.max() ?? 1
        ScanLog.shared.add(String(format: "texture seams %d max gain spread %.2f", count / 3, spread))
        return gains
    }

    private func bakeAtlas(mesh: ScanMesh, labels: [Int32], layout: ScanTextureLayout, views: [ScanTextureView], gains: [SIMD4<Float>],
                           photos: MTLTexture, indices: MTLBuffer, positions: MTLBuffer, atlasSize: Int,
                           progress: (Double) -> Void) -> MTLBuffer? {
        let texelCount = atlasSize * atlasSize
        let triangleCount = mesh.triangleCount
        guard let chartMap = device.makeBuffer(length: texelCount * 4, options: .storageModeShared),
              let triangleMap = device.makeBuffer(length: texelCount * 4, options: .storageModeShared),
              let output = device.makeBuffer(length: texelCount * 4, options: .storageModeShared) else { return nil }
        memset(triangleMap.contents(), 0, triangleMap.length)
        memset(chartMap.contents(), 0, chartMap.length)
        let chartPixels = chartMap.contents().bindMemory(to: UInt32.self, capacity: texelCount)
        for (index, chart) in layout.charts.enumerated() {
            for row in chart.atlasOrigin.y..<min(chart.atlasOrigin.y + chart.atlasExtent.y, atlasSize) {
                let start = row * atlasSize + chart.atlasOrigin.x
                let width = min(chart.atlasExtent.x, atlasSize - chart.atlasOrigin.x)
                (chartPixels + start).update(repeating: UInt32(index + 1), count: width)
            }
        }
        progress(0.2)

        let chartParameters = layout.charts.map { chart in
            ScanTextureChartParams(
                rect: SIMD4(Float(chart.atlasOrigin.x), Float(chart.atlasOrigin.y), Float(chart.atlasExtent.x), Float(chart.atlasExtent.y)),
                photo: SIMD4(chart.origin.x, chart.origin.y, chart.scale, Float(chart.label)),
                fill: SIMD4(chart.average.x, chart.average.y, chart.average.z, 0))
        }
        let vertexLabels = ScanTextureGeometry.vertexLabels(indices: mesh.indices, labels: labels, vertexCount: mesh.vertexCount)
        var cornerLabels = [SIMD4<Int32>]()
        var cornerColours = [SIMD4<UInt8>]()
        cornerLabels.reserveCapacity(triangleCount * 3)
        cornerColours.reserveCapacity(triangleCount * 3)
        for corner in 0..<(triangleCount * 3) {
            let vertex = Int(mesh.indices[corner])
            cornerLabels.append(vertexLabels[vertex])
            cornerColours.append(mesh.colours[vertex])
        }
        guard let chartBuffer = device.makeBuffer(bytes: chartParameters, length: chartParameters.count * MemoryLayout<ScanTextureChartParams>.stride, options: .storageModeShared),
              let uvBuffer = device.makeBuffer(bytes: layout.cornerUV, length: layout.cornerUV.count * 8, options: .storageModeShared),
              let labelBuffer = device.makeBuffer(bytes: cornerLabels, length: cornerLabels.count * 16, options: .storageModeShared),
              let colourBuffer = device.makeBuffer(bytes: cornerColours, length: cornerColours.count * 4, options: .storageModeShared),
              let gainBuffer = device.makeBuffer(bytes: gains, length: gains.count * 16, options: .storageModeShared),
              let viewBuffer = device.makeBuffer(bytes: views, length: views.count * MemoryLayout<ScanTextureView>.stride, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }

        var uvLayout = SIMD3<UInt32>(UInt32(triangleCount), UInt32(atlasSize), UInt32(atlasSize))
        encoder.setBuffer(uvBuffer, offset: 0, index: 0)
        encoder.setBuffer(triangleMap, offset: 0, index: 1)
        encoder.setBytes(&uvLayout, length: MemoryLayout<SIMD3<UInt32>>.stride, index: 2)
        dispatch(encoder, rasterUV, count: triangleCount)

        var atlas = SIMD2<UInt32>(UInt32(atlasSize), UInt32(atlasSize))
        encoder.setComputePipelineState(bake)
        encoder.setBuffer(chartMap, offset: 0, index: 0)
        encoder.setBuffer(triangleMap, offset: 0, index: 1)
        encoder.setBuffer(chartBuffer, offset: 0, index: 2)
        encoder.setBuffer(positions, offset: 0, index: 3)
        encoder.setBuffer(indices, offset: 0, index: 4)
        encoder.setBuffer(uvBuffer, offset: 0, index: 5)
        encoder.setBuffer(labelBuffer, offset: 0, index: 6)
        encoder.setBuffer(colourBuffer, offset: 0, index: 7)
        encoder.setBuffer(gainBuffer, offset: 0, index: 8)
        encoder.setBuffer(viewBuffer, offset: 0, index: 9)
        encoder.setBuffer(output, offset: 0, index: 10)
        encoder.setBytes(&atlas, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 11)
        encoder.setTexture(photos, index: 0)
        let width = bake.threadExecutionWidth
        let height = max(1, min(8, bake.maxTotalThreadsPerThreadgroup / width))
        encoder.dispatchThreads(MTLSize(width: atlasSize, height: atlasSize, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return nil }
        progress(1)
        return output
    }

    private func encode(_ atlas: MTLBuffer, size: Int) -> Data? {
        let data = Data(bytes: atlas.contents(), count: size * size * 4)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: Self.jpegQuality)
    }

    private func texturedMesh(_ mesh: ScanMesh, layout: ScanTextureLayout, atlasSize: Int) -> ScanMesh {
        var result = ScanMesh(positions: [], normals: [], colours: [], indices: [])
        var remap = [UInt64: UInt32](minimumCapacity: mesh.vertexCount + mesh.vertexCount / 4)
        result.indices.reserveCapacity(mesh.indices.count)
        let inverse = 1 / Float(atlasSize)
        for corner in 0..<mesh.indices.count {
            let vertex = Int(mesh.indices[corner])
            let chart = layout.chartOfTriangle[corner / 3]
            let key = UInt64(vertex) << 32 | UInt64(chart)
            if let existing = remap[key] {
                result.indices.append(existing)
            } else {
                let id = UInt32(result.positions.count)
                remap[key] = id
                result.positions.append(mesh.positions[vertex])
                result.normals.append(mesh.normals[vertex])
                result.colours.append(mesh.colours[vertex])
                result.uvs.append(layout.cornerUV[corner] * inverse)
                result.indices.append(id)
            }
        }
        return result
    }
}
