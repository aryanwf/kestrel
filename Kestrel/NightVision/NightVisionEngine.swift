import Metal
import CoreVideo
import QuartzCore

struct DepthSnapshot {
    let texture: MTLTexture
    let width: Int
    let height: Int
    let intrinsics: SIMD4<Float>
    let basis: SIMD4<Float>
    let sensor: DepthSensor
}

struct DepthSummary {
    var nearest: Float?
    var validFraction: Float
    var time: Double
}

final class NightVisionEngine {
    let device: MTLDevice

    var onSummary: ((DepthSummary) -> Void)?

    private let lock = NSLock()
    private let clusterer = DepthClusterer()
    private static let ringSize = 3
    private var ring: [MTLTexture] = []
    private var ringIndex = 0
    private var ringFormat = MTLPixelFormat.invalid
    private var ringWidth = 0
    private var ringHeight = 0
    private var latest: DepthSnapshot?
    private var latestClusters: [DepthCluster] = []
    private var lastFrameTime = 0.0
    private var lastSummaryTime = 0.0

    static let outlineCapacity = 2048
    private let scratch = UnsafeMutablePointer<SIMD4<Float>>.allocate(capacity: NightVisionEngine.outlineCapacity)
    private let published = UnsafeMutablePointer<SIMD4<Float>>.allocate(capacity: NightVisionEngine.outlineCapacity)
    private var publishedCount = 0

    init?() {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        self.device = device
    }

    deinit {
        scratch.deallocate()
        published.deallocate()
    }

    var lastFrameWallTime: Double {
        lock.lock()
        defer { lock.unlock() }
        return lastFrameTime
    }

    func snapshot() -> DepthSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func clusters() -> [DepthCluster] {
        lock.lock()
        defer { lock.unlock() }
        return latestClusters
    }

    func copyOutline(into target: UnsafeMutablePointer<SIMD4<Float>>, capacity: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let count = min(publishedCount, capacity)
        if count > 0 { target.update(from: published, count: count) }
        return count
    }

    func reset() {
        lock.lock()
        latest = nil
        latestClusters = []
        publishedCount = 0
        lastFrameTime = 0
        lock.unlock()
    }

    func ingest(_ frame: DepthFrame) {
        let buffer = frame.buffer
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let isHalf = type == kCVPixelFormatType_DepthFloat16
        guard isHalf || type == kCVPixelFormatType_DepthFloat32 else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)

        guard let texture = nextTexture(format: isHalf ? .r16Float : .r32Float, width: width, height: height) else { return }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: rowBytes)

        let analysis = clusterer.analyse(base: base, rowBytes: rowBytes, width: width, height: height, isHalf: isHalf,
                                         frame: frame, outline: scratch, outlineCapacity: Self.outlineCapacity)
        let now = CACurrentMediaTime()
        lock.lock()
        latest = DepthSnapshot(texture: texture, width: width, height: height,
                               intrinsics: frame.intrinsics, basis: frame.basis, sensor: frame.sensor)
        latestClusters = analysis.clusters
        published.update(from: scratch, count: analysis.outlineCount)
        publishedCount = analysis.outlineCount
        lastFrameTime = now
        let due = now - lastSummaryTime >= 0.15
        if due { lastSummaryTime = now }
        lock.unlock()

        if due {
            onSummary?(DepthSummary(nearest: analysis.nearest, validFraction: analysis.validFraction, time: now))
        }
    }

    private func nextTexture(format: MTLPixelFormat, width: Int, height: Int) -> MTLTexture? {
        if format != ringFormat || width != ringWidth || height != ringHeight || ring.isEmpty {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            var fresh: [MTLTexture] = []
            for _ in 0..<Self.ringSize {
                guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
                fresh.append(texture)
            }
            lock.lock()
            ring = fresh
            ringFormat = format
            ringWidth = width
            ringHeight = height
            ringIndex = 0
            lock.unlock()
        }
        ringIndex = (ringIndex + 1) % Self.ringSize
        return ring[ringIndex]
    }
}
