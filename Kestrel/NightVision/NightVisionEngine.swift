import Metal
import CoreVideo
import QuartzCore

struct DepthSnapshot {
    let current: MTLBuffer
    let previous: MTLBuffer?
    let arrival: Double
    let interval: Double
    let width: Int
    let height: Int
    let intrinsics: SIMD4<Float>
    let basis: SIMD4<Float>
    let sensor: DepthSensor
}

struct DepthSummary {
    var validFraction: Float
    var time: Double
}

final class NightVisionEngine: @unchecked Sendable {
    let device: MTLDevice

    var onSummary: ((DepthSummary) -> Void)?

    private let lock = NSLock()
    private let filter = DepthFilter()
    private let clusterer = DepthClusterer()
    private static let ringSize = 6
    private var ring: [MTLBuffer] = []
    private var ringIndex = 0
    private var latest: DepthSnapshot?
    private var latestClusters: [DepthCluster] = []
    private var lastFrameTime = 0.0
    private var lastSummaryTime = 0.0
    private var smoothedInterval = 1.0 / 30
    private var scanCapture = false
    private var scanInput: ScanInput?
    private var scanSequence = 0
    private var stabiliseCapture = false
    private var stabiliseInput: ScanInput?
    private var clipSink: ((DepthFrame) -> Void)?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        self.device = device
        let length = DepthFilter.count * MemoryLayout<Float>.stride
        for _ in 0..<Self.ringSize {
            guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else { return nil }
            ring.append(buffer)
        }
    }

    var lastFrameWallTime: Double {
        lock.lock()
        defer { lock.unlock() }
        return lastFrameTime
    }

    var depthHz: Double {
        lock.lock()
        defer { lock.unlock() }
        return 1 / max(smoothedInterval, 0.001)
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

    func setScanCapture(_ enabled: Bool) {
        lock.lock()
        scanCapture = enabled
        scanInput = nil
        lock.unlock()
    }

    func setStabiliseCapture(_ enabled: Bool) {
        lock.lock()
        stabiliseCapture = enabled
        stabiliseInput = nil
        lock.unlock()
    }

    func takeStabiliseInput() -> ScanInput? {
        lock.lock()
        defer { lock.unlock() }
        let input = stabiliseInput
        stabiliseInput = nil
        return input
    }

    func setClipSink(_ sink: ((DepthFrame) -> Void)?) {
        lock.lock()
        clipSink = sink
        lock.unlock()
    }

    func takeScanInput() -> ScanInput? {
        lock.lock()
        defer { lock.unlock() }
        let input = scanInput
        scanInput = nil
        return input
    }

    func reset() {
        lock.lock()
        latest = nil
        latestClusters = []
        lastFrameTime = 0
        filter.reset()
        clusterer.reset()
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

        let now = CACurrentMediaTime()
        lock.lock()
        ringIndex = (ringIndex + 1) % Self.ringSize
        let target = ring[ringIndex]
        let previous = latest?.current
        let gap = lastFrameTime > 0 ? now - lastFrameTime : smoothedInterval
        if gap > 0.005, gap < 0.25 { smoothedInterval += (gap - smoothedInterval) * 0.2 }
        let interval = smoothedInterval
        lock.unlock()

        filter.update(base: base, rowBytes: rowBytes, width: width, height: height, isHalf: isHalf,
                      minRange: frame.sensor.minRangeMetres, maxRange: frame.sensor.maxRangeMetres)
        let grid = target.contents().assumingMemoryBound(to: Float.self)
        filter.emit(into: grid)
        let analysis = clusterer.analyse(grid: UnsafePointer(grid), frame: frame, width: width, height: height, now: now)

        lock.lock()
        latest = DepthSnapshot(current: target, previous: previous, arrival: now, interval: interval,
                               width: width, height: height, intrinsics: frame.intrinsics, basis: frame.basis,
                               sensor: frame.sensor)
        latestClusters = analysis.clusters
        lastFrameTime = now
        if scanCapture || stabiliseCapture {
            scanSequence += 1
            let input = ScanInput(depth: buffer, colour: frame.colour, intrinsics: frame.intrinsics,
                                  geometryBasis: DepthOrientation(quarterTurns: frame.orientation.quarterTurns, mirrored: false).basis,
                                  imageBasis: frame.imageOrientation.basis,
                                  minRange: frame.sensor.minRangeMetres, maxRange: frame.sensor.maxRangeMetres,
                                  displayMirrored: frame.orientation.mirrored, sequence: scanSequence, head: frame.head)
            if scanCapture { scanInput = input }
            if stabiliseCapture {
                var limited = input
                limited.maxRange = min(input.maxRange, StabilisedView.farMetres)
                stabiliseInput = limited
            }
        }
        let due = now - lastSummaryTime >= 0.15
        if due { lastSummaryTime = now }
        let sink = clipSink
        lock.unlock()

        sink?(frame)

        if due {
            onSummary?(DepthSummary(validFraction: analysis.validFraction, time: now))
        }
    }
}
