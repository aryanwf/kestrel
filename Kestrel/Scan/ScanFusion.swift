import Metal
import CoreVideo
import simd

struct ScanFrameParams {
    var intrinsics: SIMD4<Float>
    var basis: SIMD4<Float>
    var imageBasis: SIMD4<Float>
    var size: SIMD4<UInt32>
    var range: SIMD4<Float>
}

struct ScanVolumeParams {
    var origin: SIMD4<Float>
    var fusion: SIMD4<Float>
    var dims: SIMD4<UInt32>
}

struct ScanIcpParams {
    var intrinsics: SIMD4<Float>
    var size: SIMD4<UInt32>
    var thresholds: SIMD4<Float>
}

struct ScanFinalizeParams {
    var limits: SIMD4<Float>
    var flags: SIMD4<UInt32>
}

struct ScanPoseState {
    var camToWorld: simd_float4x4
    var worldToCam: simd_float4x4
    var candidate: simd_float4x4
    var modelWorldToCam: simd_float4x4
    var status: SIMD4<Float>
    var last: SIMD4<Float>

    static let identity = ScanPoseState(camToWorld: matrix_identity_float4x4, worldToCam: matrix_identity_float4x4,
                                        candidate: matrix_identity_float4x4, modelWorldToCam: matrix_identity_float4x4,
                                        status: SIMD4(1, 0, 0, 0), last: .zero)

    var isTracking: Bool { status.x > 0.5 }
    var lostFrames: Int { Int(status.w) }
    var position: SIMD3<Float> { SIMD3(camToWorld.columns.3.x, camToWorld.columns.3.y, camToWorld.columns.3.z) }
}

struct ScanMask {
    var cameraToVolume: simd_float4x4
    var centre: SIMD4<Float>
    var radii: SIMD4<Float>
    var limits: SIMD4<Float>

    static let none = ScanMask(cameraToVolume: matrix_identity_float4x4, centre: .zero, radii: .zero, limits: .zero)

    static func ellipsoid(cameraToVolume: simd_float4x4, centre: SIMD3<Float>, sideways: Float, up: Float, down: Float,
                          depth: Float, farthest: Float) -> ScanMask {
        ScanMask(cameraToVolume: cameraToVolume, centre: SIMD4(centre, 1), radii: SIMD4(sideways, up, depth, down),
                 limits: SIMD4(farthest, 0, 0, 0))
    }

    static func box(cameraToVolume: simd_float4x4, centre: SIMD3<Float>, half: Float, followsCamera: Bool) -> ScanMask {
        ScanMask(cameraToVolume: cameraToVolume, centre: SIMD4(centre, 2), radii: SIMD4(half, half, half, half),
                 limits: SIMD4(0, followsCamera ? 1 : 0, 0, 0))
    }
}

struct ScanDrawParams {
    var view: SIMD4<Float>
    var trig: SIMD4<Float>
    var pivot: SIMD4<Float>
    var look: SIMD4<Float>
    var tint: SIMD4<Float>
    var range: SIMD4<Float>
    var palette0: SIMD4<Float>
    var palette1: SIMD4<Float>
    var palette2: SIMD4<Float>
    var palette3: SIMD4<Float>
}

struct ScanInput {
    let depth: CVPixelBuffer
    let colour: CVPixelBuffer?
    let intrinsics: SIMD4<Float>
    let geometryBasis: SIMD4<Float>
    let imageBasis: SIMD4<Float>
    let minRange: Float
    var maxRange: Float
    let displayMirrored: Bool
    let sequence: Int
    var head: HeadPose? = nil
}

struct ScanRawMesh {
    var positions: [Float]
    var normals: [Float]
    var colours: [UInt8]
    var indices: [UInt32]
}

struct ScanVolumeSetup {
    var origin: SIMD3<Float>
    var size: Float
    var resolution: Int
    var maxWeight: Float
    var truncationVoxels: Float
}

final class ScanFusion {
    static let levelCount = 3
    private static let iterations = [2, 3, 4]
    private static let seededIterations = [1, 1, 2]
    private static let meshVertexCapacity = 1_500_000
    private static let meshTriangleCapacity = 3_000_000
    private static let rawRingSize = 3

    let device: MTLDevice
    var onFrame: ((ScanPoseState, Bool) -> Void)?
    var onInput: ((ScanPoseState, ScanInput, Bool) -> Void)?

    private let queue: MTLCommandQueue
    private let bilateral: MTLComputePipelineState
    private let downsampleDepth: MTLComputePipelineState
    private let vertexMap: MTLComputePipelineState
    private let normalMap: MTLComputePipelineState
    private let icpInit: MTLComputePipelineState
    private let poseSeed: MTLComputePipelineState
    private let icpReduce: MTLComputePipelineState
    private let icpSolve: MTLComputePipelineState
    private let icpFinalize: MTLComputePipelineState
    private let integrate: MTLComputePipelineState
    private let raycast: MTLComputePipelineState
    private let downsampleModel: MTLComputePipelineState
    private let downsampleVolume: MTLComputePipelineState
    private let meshVertices: MTLComputePipelineState
    private let meshQuads: MTLComputePipelineState
    private let stateBuffer: MTLBuffer
    private let partials: MTLBuffer
    private let placeholderColour: MTLTexture
    private var textureCache: CVMetalTextureCache?
    private let pending = DispatchGroup()

    private var setup = ScanVolumeSetup(origin: .zero, size: 0.6, resolution: 256, maxWeight: 64, truncationVoxels: 5)
    private var volume: MTLBuffer?
    private var voxelColours: MTLBuffer?
    private var configuredWidth = 0
    private var configuredHeight = 0
    private var configuredHalf = false
    private var rawRing: [MTLTexture] = []
    private var ringIndex = 0
    private var filteredDepth: MTLTexture?
    private var depthLevels: [MTLTexture] = []
    private var vertexLevels: [MTLTexture] = []
    private var normalLevels: [MTLTexture] = []
    private var modelVertexLevels: [MTLTexture] = []
    private var modelNormalLevels: [MTLTexture] = []
    private var modelColourTexture: MTLTexture?
    private var frameIndex = 0
    private(set) var isActive = false
    private(set) var lastIntrinsics = SIMD4<Float>.zero
    private(set) var lastGeometryBasis = SIMD4<Float>(1, 0, 0, 1)
    private(set) var lastDisplayMirrored = false

    var resolution: Int { setup.resolution }
    var volumeSize: Float { setup.size }
    var volumeOrigin: SIMD3<Float> { setup.origin }
    var volumeCentre: SIMD3<Float> { setup.origin + SIMD3(repeating: setup.size / 2) }
    var voxelSize: Float { setup.size / Float(setup.resolution) }
    var currentSetup: ScanVolumeSetup { setup }

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary() else { return nil }
        func make(_ name: String) -> MTLComputePipelineState? {
            guard let function = library.makeFunction(name: name) else { return nil }
            return try? device.makeComputePipelineState(function: function)
        }
        guard let bilateral = make("scanBilateral"),
              let downsampleDepth = make("scanDownsampleDepth"),
              let vertexMap = make("scanVertexMap"),
              let normalMap = make("scanNormalMap"),
              let icpInit = make("scanIcpInit"),
              let poseSeed = make("scanPoseSeed"),
              let icpReduce = make("scanIcpReduce"),
              let icpSolve = make("scanIcpSolve"),
              let icpFinalize = make("scanIcpFinalize"),
              let integrate = make("scanIntegrate"),
              let raycast = make("scanRaycast"),
              let downsampleModel = make("scanDownsampleModel"),
              let downsampleVolume = make("scanDownsampleVolume"),
              let meshVertices = make("scanMeshVertices"),
              let meshQuads = make("scanMeshQuads"),
              let stateBuffer = device.makeBuffer(length: MemoryLayout<ScanPoseState>.stride, options: .storageModeShared),
              let partials = device.makeBuffer(length: 8192 * 32 * MemoryLayout<Float>.stride, options: .storageModePrivate)
        else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let placeholder = device.makeTexture(descriptor: descriptor) else { return nil }

        self.device = device
        self.queue = queue
        self.bilateral = bilateral
        self.downsampleDepth = downsampleDepth
        self.vertexMap = vertexMap
        self.normalMap = normalMap
        self.icpInit = icpInit
        self.poseSeed = poseSeed
        self.icpReduce = icpReduce
        self.icpSolve = icpSolve
        self.icpFinalize = icpFinalize
        self.integrate = integrate
        self.raycast = raycast
        self.downsampleModel = downsampleModel
        self.downsampleVolume = downsampleVolume
        self.meshVertices = meshVertices
        self.meshQuads = meshQuads
        self.stateBuffer = stateBuffer
        self.partials = partials
        self.placeholderColour = placeholder
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    var previewVertices: MTLTexture? { modelVertexLevels.first }
    var previewNormals: MTLTexture? { modelNormalLevels.first }
    var previewColours: MTLTexture? { modelColourTexture }
    var poseBuffer: MTLBuffer { stateBuffer }

    func begin(_ newSetup: ScanVolumeSetup) -> Bool {
        let count = newSetup.resolution * newSetup.resolution * newSetup.resolution
        guard let volume = device.makeBuffer(length: count * 4, options: .storageModePrivate),
              let colours = device.makeBuffer(length: count * 4, options: .storageModePrivate),
              let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return false }
        blit.fill(buffer: volume, range: 0..<volume.length, value: 0)
        blit.fill(buffer: colours, range: 0..<colours.length, value: 0)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        self.volume = volume
        self.voxelColours = colours
        setup = newSetup
        frameIndex = 0
        resetPose()
        isActive = true
        return true
    }

    func end() {
        isActive = false
    }

    func release() {
        isActive = false
        pending.wait()
        volume = nil
        voxelColours = nil
        modelVertexLevels = []
        modelNormalLevels = []
        modelColourTexture = nil
        configuredWidth = 0
    }

    func makeCommands() -> MTLCommandBuffer? {
        queue.makeCommandBuffer()
    }

    func resetPose() {
        stateBuffer.contents().storeBytes(of: ScanPoseState.identity, as: ScanPoseState.self)
    }

    func currentPose() -> ScanPoseState {
        stateBuffer.contents().load(as: ScanPoseState.self)
    }

    func halveResolution() -> Bool {
        guard isActive, setup.resolution >= 256, let volume, let voxelColours else { return false }
        let newSize = setup.resolution / 2
        let count = newSize * newSize * newSize
        guard let halfVolume = device.makeBuffer(length: count * 4, options: .storageModePrivate),
              let halfColours = device.makeBuffer(length: count * 4, options: .storageModePrivate),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return false }
        pending.wait()
        var sourceSize = UInt32(setup.resolution)
        encoder.setComputePipelineState(downsampleVolume)
        encoder.setBuffer(volume, offset: 0, index: 0)
        encoder.setBuffer(voxelColours, offset: 0, index: 1)
        encoder.setBuffer(halfVolume, offset: 0, index: 2)
        encoder.setBuffer(halfColours, offset: 0, index: 3)
        encoder.setBytes(&sourceSize, length: 4, index: 4)
        encoder.dispatchThreads(MTLSize(width: newSize, height: newSize, depth: newSize),
                                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 4))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        self.volume = halfVolume
        self.voxelColours = halfColours
        setup.resolution = newSize
        return true
    }

    private func makeTexture(_ format: MTLPixelFormat, _ width: Int, _ height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(width, 1), height: max(height, 1), mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }

    private func configure(width: Int, height: Int, isHalf: Bool) -> Bool {
        var ring: [MTLTexture] = []
        for _ in 0..<Self.rawRingSize {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: isHalf ? .r16Float : .r32Float,
                                                                      width: width, height: height, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor) else { return false }
            ring.append(texture)
        }
        guard let filtered = makeTexture(.r32Float, width, height) else { return false }
        var depths: [MTLTexture] = []
        var vertices: [MTLTexture] = []
        var normals: [MTLTexture] = []
        var modelVertices: [MTLTexture] = []
        var modelNormals: [MTLTexture] = []
        for level in 0..<Self.levelCount {
            let w = max(1, width >> (level + 1))
            let h = max(1, height >> (level + 1))
            guard let depth = makeTexture(.r32Float, w, h),
                  let vertex = makeTexture(.rgba32Float, w, h),
                  let normal = makeTexture(.rgba32Float, w, h),
                  let modelVertex = makeTexture(.rgba32Float, w, h),
                  let modelNormal = makeTexture(.rgba32Float, w, h) else { return false }
            depths.append(depth)
            vertices.append(vertex)
            normals.append(normal)
            modelVertices.append(modelVertex)
            modelNormals.append(modelNormal)
        }
        guard let colour = makeTexture(.rgba8Unorm, max(1, width >> 1), max(1, height >> 1)) else { return false }
        rawRing = ring
        filteredDepth = filtered
        depthLevels = depths
        vertexLevels = vertices
        normalLevels = normals
        modelVertexLevels = modelVertices
        modelNormalLevels = modelNormals
        modelColourTexture = colour
        configuredWidth = width
        configuredHeight = height
        configuredHalf = isHalf
        return true
    }

    private func levelIntrinsics(_ base: SIMD4<Float>, level: Int) -> SIMD4<Float> {
        base * (1 / Float(1 << (level + 1)))
    }

    private func colourTexture(for buffer: CVPixelBuffer?) -> (MTLTexture, CVMetalTexture?)? {
        guard let buffer, let cache = textureCache,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        var created: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm,
                                                               CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &created)
        guard status == kCVReturnSuccess, let created, let texture = CVMetalTextureGetTexture(created) else { return nil }
        return (texture, created)
    }

    @discardableResult
    func encode(_ input: ScanInput, guess: simd_float4x4, integrating: Bool, fillHoles: Bool,
                mask: ScanMask = .none, seed: simd_float4x4? = nil, lockPose: Bool = false, into commands: MTLCommandBuffer) -> Bool {
        guard isActive, let volume, let voxelColours else { return false }
        let type = CVPixelBufferGetPixelFormatType(input.depth)
        let isHalf = type == kCVPixelFormatType_DepthFloat16
        guard isHalf || type == kCVPixelFormatType_DepthFloat32 else { return false }
        let width = CVPixelBufferGetWidth(input.depth)
        let height = CVPixelBufferGetHeight(input.depth)
        if width != configuredWidth || height != configuredHeight || isHalf != configuredHalf {
            guard configure(width: width, height: height, isHalf: isHalf) else { return false }
            frameIndex = 0
            resetPose()
        }
        guard let filtered = filteredDepth, let modelColour = modelColourTexture else { return false }

        ringIndex = (ringIndex + 1) % Self.rawRingSize
        let raw = rawRing[ringIndex]
        CVPixelBufferLockBaseAddress(input.depth, .readOnly)
        if let base = CVPixelBufferGetBaseAddress(input.depth) {
            raw.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base,
                        bytesPerRow: CVPixelBufferGetBytesPerRow(input.depth))
        }
        CVPixelBufferUnlockBaseAddress(input.depth, .readOnly)

        let colour = colourTexture(for: input.colour)
        guard let encoder = commands.makeComputeCommandEncoder() else { return false }
        lastIntrinsics = input.intrinsics
        lastGeometryBasis = input.geometryBasis
        lastDisplayMirrored = input.displayMirrored

        var frame = ScanFrameParams(intrinsics: input.intrinsics, basis: input.geometryBasis, imageBasis: input.imageBasis,
                                    size: SIMD4(UInt32(width), UInt32(height), colour == nil ? 0 : 1, fillHoles ? 1 : 0),
                                    range: SIMD4(input.minRange, input.maxRange, 0, 0))
        encoder.setComputePipelineState(bilateral)
        encoder.setTexture(raw, index: 0)
        encoder.setTexture(filtered, index: 1)
        var maskParams = mask
        encoder.setBytes(&frame, length: MemoryLayout<ScanFrameParams>.stride, index: 0)
        encoder.setBytes(&maskParams, length: MemoryLayout<ScanMask>.stride, index: 1)
        encoder.setBuffer(stateBuffer, offset: 0, index: 2)
        dispatch(encoder, bilateral, width: width, height: height)

        for level in 0..<Self.levelCount {
            let source = level == 0 ? filtered : depthLevels[level - 1]
            let target = depthLevels[level]
            encoder.setComputePipelineState(downsampleDepth)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(target, index: 1)
            dispatch(encoder, downsampleDepth, width: target.width, height: target.height)
        }

        for level in 0..<Self.levelCount {
            var params = frame
            params.intrinsics = levelIntrinsics(input.intrinsics, level: level)
            params.size = SIMD4(UInt32(depthLevels[level].width), UInt32(depthLevels[level].height), 0, 0)
            encoder.setComputePipelineState(vertexMap)
            encoder.setTexture(depthLevels[level], index: 0)
            encoder.setTexture(vertexLevels[level], index: 1)
            encoder.setBytes(&params, length: MemoryLayout<ScanFrameParams>.stride, index: 0)
            dispatch(encoder, vertexMap, width: params.size.x, height: params.size.y)
            encoder.setComputePipelineState(normalMap)
            encoder.setTexture(vertexLevels[level], index: 0)
            encoder.setTexture(normalLevels[level], index: 1)
            dispatch(encoder, normalMap, width: params.size.x, height: params.size.y)
        }

        var guessMatrix = frameIndex == 0 ? matrix_identity_float4x4 : guess
        var seedMatrix = seed ?? matrix_identity_float4x4
        if seed != nil {
            encoder.setComputePipelineState(poseSeed)
            encoder.setBuffer(stateBuffer, offset: 0, index: 0)
            encoder.setBytes(&seedMatrix, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        } else {
            encoder.setComputePipelineState(icpInit)
            encoder.setBuffer(stateBuffer, offset: 0, index: 0)
            encoder.setBytes(&guessMatrix, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        }
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))

        if frameIndex > 0, !lockPose {
            let distance = seed != nil ? 0.03 : max(0.02, setup.size * 0.07)
            let passes = seed != nil ? Self.seededIterations : Self.iterations
            for level in stride(from: Self.levelCount - 1, through: 0, by: -1) {
                let target = vertexLevels[level]
                let groupsX = (target.width + 15) / 16
                let groupsY = (target.height + 15) / 16
                var icp = ScanIcpParams(intrinsics: levelIntrinsics(input.intrinsics, level: level),
                                        size: SIMD4(UInt32(target.width), UInt32(target.height), UInt32(groupsX), UInt32(groupsY)),
                                        thresholds: SIMD4(distance, 0.8, 0, 0))
                var groupCount = UInt32(groupsX * groupsY)
                for _ in 0..<passes[level] {
                    encoder.setComputePipelineState(icpReduce)
                    encoder.setTexture(vertexLevels[level], index: 0)
                    encoder.setTexture(normalLevels[level], index: 1)
                    encoder.setTexture(modelVertexLevels[level], index: 2)
                    encoder.setTexture(modelNormalLevels[level], index: 3)
                    encoder.setBuffer(stateBuffer, offset: 0, index: 0)
                    encoder.setBytes(&icp, length: MemoryLayout<ScanIcpParams>.stride, index: 1)
                    encoder.setBuffer(partials, offset: 0, index: 2)
                    encoder.dispatchThreadgroups(MTLSize(width: groupsX, height: groupsY, depth: 1),
                                                 threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                    encoder.setComputePipelineState(icpSolve)
                    encoder.setBuffer(partials, offset: 0, index: 0)
                    encoder.setBuffer(stateBuffer, offset: 0, index: 1)
                    encoder.setBytes(&groupCount, length: 4, index: 2)
                    encoder.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                                 threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
                }
            }
        }

        let finest = vertexLevels[0]
        let minimumInliers = max(60, Float(finest.width * finest.height) * 0.004)
        var finalize = ScanFinalizeParams(limits: SIMD4(minimumInliers, 0.012, 0.15, 0.5),
                                          flags: SIMD4(frameIndex == 0 ? 1 : 0, seed != nil ? 1 : 0, 0, 0))
        encoder.setComputePipelineState(icpFinalize)
        encoder.setBuffer(stateBuffer, offset: 0, index: 0)
        encoder.setBytes(&finalize, length: MemoryLayout<ScanFinalizeParams>.stride, index: 1)
        encoder.setBytes(&seedMatrix, length: MemoryLayout<simd_float4x4>.stride, index: 2)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))

        var volumeParams = ScanVolumeParams(
            origin: SIMD4(setup.origin.x, setup.origin.y, setup.origin.z, voxelSize),
            fusion: SIMD4(voxelSize * setup.truncationVoxels, setup.maxWeight, 24, 0),
            dims: SIMD4(UInt32(setup.resolution), 0, 0, 0))

        if integrating {
            encoder.setComputePipelineState(integrate)
            encoder.setTexture(filtered, index: 0)
            encoder.setTexture(colour?.0 ?? placeholderColour, index: 1)
            encoder.setBuffer(volume, offset: 0, index: 0)
            encoder.setBuffer(voxelColours, offset: 0, index: 1)
            encoder.setBuffer(stateBuffer, offset: 0, index: 2)
            encoder.setBytes(&frame, length: MemoryLayout<ScanFrameParams>.stride, index: 3)
            encoder.setBytes(&volumeParams, length: MemoryLayout<ScanVolumeParams>.stride, index: 4)
            encoder.dispatchThreads(MTLSize(width: setup.resolution, height: setup.resolution, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }

        var cast = frame
        cast.intrinsics = levelIntrinsics(input.intrinsics, level: 0)
        cast.size = SIMD4(UInt32(finest.width), UInt32(finest.height), 0, 0)
        encoder.setComputePipelineState(raycast)
        encoder.setTexture(modelVertexLevels[0], index: 0)
        encoder.setTexture(modelNormalLevels[0], index: 1)
        encoder.setTexture(modelColour, index: 2)
        encoder.setBuffer(volume, offset: 0, index: 0)
        encoder.setBuffer(voxelColours, offset: 0, index: 1)
        encoder.setBuffer(stateBuffer, offset: 0, index: 2)
        encoder.setBytes(&cast, length: MemoryLayout<ScanFrameParams>.stride, index: 3)
        encoder.setBytes(&volumeParams, length: MemoryLayout<ScanVolumeParams>.stride, index: 4)
        dispatch(encoder, raycast, width: finest.width, height: finest.height)

        for level in 1..<Self.levelCount {
            encoder.setComputePipelineState(downsampleModel)
            encoder.setTexture(modelVertexLevels[level - 1], index: 0)
            encoder.setTexture(modelNormalLevels[level - 1], index: 1)
            encoder.setTexture(modelVertexLevels[level], index: 2)
            encoder.setTexture(modelNormalLevels[level], index: 3)
            dispatch(encoder, downsampleModel, width: modelVertexLevels[level].width, height: modelVertexLevels[level].height)
        }
        encoder.endEncoding()

        frameIndex += 1
        pending.enter()
        let buffer = stateBuffer
        let colourHold = colour?.1
        let inputHold = input
        commands.addCompletedHandler { [weak self] _ in
            _ = (colourHold, inputHold.depth)
            let state = buffer.contents().load(as: ScanPoseState.self)
            self?.onInput?(state, inputHold, integrating)
            self?.onFrame?(state, integrating)
            self?.pending.leave()
        }
        if frameIndex % 120 == 0, let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }
        return true
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = pipeline.threadExecutionWidth
        let h = max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / w))
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, width: UInt32, height: UInt32) {
        dispatch(encoder, pipeline, width: Int(width), height: Int(height))
    }

    func extractMesh() -> ScanRawMesh? {
        pending.wait()
        guard let volume, let voxelColours else { return nil }
        let n = setup.resolution
        let vertexCapacity = Self.meshVertexCapacity
        let triangleCapacity = Self.meshTriangleCapacity
        guard let cells = device.makeBuffer(length: n * n * n * 4, options: .storageModePrivate),
              let positions = device.makeBuffer(length: vertexCapacity * 12, options: .storageModeShared),
              let normals = device.makeBuffer(length: vertexCapacity * 12, options: .storageModeShared),
              let colours = device.makeBuffer(length: vertexCapacity * 4, options: .storageModeShared),
              let triangles = device.makeBuffer(length: triangleCapacity * 12, options: .storageModeShared),
              let counters = device.makeBuffer(length: 16, options: .storageModeShared),
              let commands = queue.makeCommandBuffer() else { return nil }
        counters.contents().initializeMemory(as: UInt32.self, repeating: 0, count: 4)

        if let blit = commands.makeBlitCommandEncoder() {
            blit.fill(buffer: cells, range: 0..<cells.length, value: 0)
            blit.endEncoding()
        }
        var params = ScanVolumeParams(origin: SIMD4(setup.origin.x, setup.origin.y, setup.origin.z, voxelSize),
                                      fusion: SIMD4(voxelSize * setup.truncationVoxels, setup.maxWeight, 24, 0),
                                      dims: SIMD4(UInt32(n), 0, 0, 0))
        var vertexLimit = UInt32(vertexCapacity)
        var triangleLimit = UInt32(triangleCapacity)
        guard let encoder = commands.makeComputeCommandEncoder() else { return nil }
        let groups = MTLSize(width: 8, height: 8, depth: 4)
        let grid = MTLSize(width: n, height: n, depth: n)
        encoder.setComputePipelineState(meshVertices)
        encoder.setBuffer(volume, offset: 0, index: 0)
        encoder.setBuffer(voxelColours, offset: 0, index: 1)
        encoder.setBuffer(cells, offset: 0, index: 2)
        encoder.setBuffer(positions, offset: 0, index: 3)
        encoder.setBuffer(normals, offset: 0, index: 4)
        encoder.setBuffer(colours, offset: 0, index: 5)
        encoder.setBuffer(counters, offset: 0, index: 6)
        encoder.setBytes(&params, length: MemoryLayout<ScanVolumeParams>.stride, index: 7)
        encoder.setBytes(&vertexLimit, length: 4, index: 8)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: groups)
        encoder.setComputePipelineState(meshQuads)
        encoder.setBuffer(volume, offset: 0, index: 0)
        encoder.setBuffer(cells, offset: 0, index: 1)
        encoder.setBuffer(positions, offset: 0, index: 2)
        encoder.setBuffer(normals, offset: 0, index: 3)
        encoder.setBuffer(triangles, offset: 0, index: 4)
        encoder.setBuffer(counters, offset: 0, index: 5)
        encoder.setBytes(&params, length: MemoryLayout<ScanVolumeParams>.stride, index: 6)
        encoder.setBytes(&triangleLimit, length: 4, index: 7)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: groups)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()

        let counts = counters.contents().bindMemory(to: UInt32.self, capacity: 4)
        let vertexCount = min(Int(counts[0]), vertexCapacity)
        let triangleCount = min(Int(counts[1]), triangleCapacity)
        guard vertexCount > 0, triangleCount > 0 else { return nil }
        return ScanRawMesh(
            positions: Array(UnsafeBufferPointer(start: positions.contents().bindMemory(to: Float.self, capacity: vertexCount * 3), count: vertexCount * 3)),
            normals: Array(UnsafeBufferPointer(start: normals.contents().bindMemory(to: Float.self, capacity: vertexCount * 3), count: vertexCount * 3)),
            colours: Array(UnsafeBufferPointer(start: colours.contents().bindMemory(to: UInt8.self, capacity: vertexCount * 4), count: vertexCount * 4)),
            indices: Array(UnsafeBufferPointer(start: triangles.contents().bindMemory(to: UInt32.self, capacity: triangleCount * 3), count: triangleCount * 3)))
    }
}
