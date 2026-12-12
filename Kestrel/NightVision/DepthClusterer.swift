import Foundation
import simd

struct DepthCluster: Equatable {
    var id: Int
    var bounds: SIMD4<Float>
    var depth: Float
    var area: Int
    var imageRect: SIMD4<Float>
}

struct DepthAnalysis {
    var clusters: [DepthCluster] = []
    var validFraction: Float = 0
}

final class DepthClusterer {
    private static let columns = DepthFilter.width / 2
    private static let rows = DepthFilter.height / 2
    private static let cellCount = columns * rows
    private static let binWidth: Float = 0.02
    private static let farBinWidth: Float = 0.05
    private static let minimumValid = 150
    private static let minimumArea = 25
    private static let minimumPhysicalArea: Float = 0.01
    private static let planeIterations = 40
    private static let planeSampleStride = 3
    private static let maximumCandidates = 8
    private static let maximumTracks = 12
    private static let stableSeconds = 0.3
    private static let stableHits = 4
    private static let coastSeconds = 0.35
    private static let reportedSeconds = 0.2
    private static let maximumReported = 4

    private struct Candidate {
        var area: Int
        var depth: Float
        var bounds: SIMD4<Float>
        var imageRect: SIMD4<Float>
    }

    private struct ClusterTrack {
        var id: Int
        var bounds: SIMD4<Float>
        var imageRect: SIMD4<Float>
        var depth: Float
        var area: Int
        var firstSeen: Double
        var lastSeen: Double
        var hits: Int
        var matched: Bool
    }

    private var depths = [Float](repeating: 0, count: DepthClusterer.cellCount)
    private var rayX = [Float](repeating: 0, count: DepthClusterer.cellCount)
    private var rayY = [Float](repeating: 0, count: DepthClusterer.cellCount)
    private var removed = [Bool](repeating: false, count: DepthClusterer.cellCount)
    private var foreground = [Bool](repeating: false, count: DepthClusterer.cellCount)
    private var labels = [Int32](repeating: -1, count: DepthClusterer.cellCount)
    private var stack = [Int32](repeating: 0, count: DepthClusterer.cellCount)
    private var members = [Int32](repeating: 0, count: DepthClusterer.cellCount)
    private var farHistogram = [Int](repeating: 0, count: 104)
    private var depthBins = [Int](repeating: 0, count: 260)
    private var candidates: [Candidate] = []
    private var tracks: [ClusterTrack] = []
    private var rayKey = SIMD4<Float>(repeating: -1)
    private var rayWidth = 0
    private var randomState: UInt32 = 2_463_534_242
    private var nextID = 1

    init() {
        candidates.reserveCapacity(Self.maximumCandidates * 3)
        tracks.reserveCapacity(Self.maximumTracks + 1)
    }

    func reset() {
        tracks.removeAll(keepingCapacity: true)
        candidates.removeAll(keepingCapacity: true)
    }

    func analyse(grid: UnsafePointer<Float>, frame: DepthFrame, width: Int, height: Int, now: Double) -> DepthAnalysis {
        prepareRays(frame: frame, width: width, height: height)
        let columns = Self.columns
        let rows = Self.rows
        let fullWidth = DepthFilter.width
        for i in 0..<farHistogram.count { farHistogram[i] = 0 }
        var validCount = 0
        for cy in 0..<rows {
            for cx in 0..<columns {
                let base = cy * 2 * fullWidth + cx * 2
                var depth = grid[base]
                if depth <= 0 { depth = grid[base + 1] }
                if depth <= 0 { depth = grid[base + fullWidth] }
                if depth <= 0 { depth = grid[base + fullWidth + 1] }
                let index = cy * columns + cx
                depths[index] = depth
                removed[index] = false
                foreground[index] = false
                labels[index] = -1
                if depth > 0 {
                    validCount += 1
                    farHistogram[min(farHistogram.count - 1, Int(depth / Self.farBinWidth))] += 1
                }
            }
        }

        var result = DepthAnalysis()
        result.validFraction = Float(validCount) / Float(Self.cellCount)
        candidates.removeAll(keepingCapacity: true)
        if validCount >= Self.minimumValid {
            let far = farPercentile(validCount: validCount)
            removePlanes(validCount: validCount, far: far)
            markForeground(far: far)
            findCandidates(frame: frame, width: width, height: height)
        }
        updateTracks(now: now)

        var reported: [DepthCluster] = []
        for track in tracks where isReported(track, now: now) {
            reported.append(DepthCluster(id: track.id, bounds: track.bounds, depth: track.depth, area: track.area,
                                        imageRect: track.imageRect))
        }
        reported.sort { $0.depth < $1.depth }
        if reported.count > Self.maximumReported { reported.removeLast(reported.count - Self.maximumReported) }
        result.clusters = reported
        return result
    }

    private func isReported(_ track: ClusterTrack, now: Double) -> Bool {
        now - track.firstSeen >= Self.stableSeconds && track.hits >= Self.stableHits
            && now - track.lastSeen <= Self.reportedSeconds
    }

    private func prepareRays(frame: DepthFrame, width: Int, height: Int) {
        guard frame.intrinsics != rayKey || width != rayWidth else { return }
        rayKey = frame.intrinsics
        rayWidth = width
        let k = frame.intrinsics
        for cy in 0..<Self.rows {
            let py = Float(cy * 2 + 1) / Float(DepthFilter.height) * Float(height)
            for cx in 0..<Self.columns {
                let px = Float(cx * 2 + 1) / Float(DepthFilter.width) * Float(width)
                let index = cy * Self.columns + cx
                rayX[index] = (px - k.z) / k.x
                rayY[index] = (py - k.w) / k.y
            }
        }
    }

    private func farPercentile(validCount: Int) -> Float {
        let target = max(1, validCount * 9 / 10)
        var running = 0
        for (bin, count) in farHistogram.enumerated() {
            running += count
            if running >= target { return (Float(bin) + 0.5) * Self.farBinWidth }
        }
        return Float(farHistogram.count) * Self.farBinWidth
    }

    private func nextRandom() -> Int {
        randomState ^= randomState << 13
        randomState ^= randomState >> 17
        randomState ^= randomState << 5
        return Int(randomState)
    }

    private func randomValidCell() -> Int? {
        for _ in 0..<8 {
            let index = nextRandom() % Self.cellCount
            if depths[index] > 0, !removed[index] { return index }
        }
        return nil
    }

    private func point(_ index: Int) -> SIMD3<Float> {
        let depth = depths[index]
        return SIMD3(rayX[index] * depth, rayY[index] * depth, depth)
    }

    private func removePlanes(validCount: Int, far: Float) {
        for _ in 0..<2 {
            var bestInliers = 0
            var bestNormal = SIMD3<Float>(0, 0, 1)
            var bestOffset: Float = 0
            for _ in 0..<Self.planeIterations {
                guard let a = randomValidCell(), let b = randomValidCell(), let c = randomValidCell() else { continue }
                let pa = point(a)
                var normal = simd_cross(point(b) - pa, point(c) - pa)
                let length = simd_length(normal)
                if length < 1e-5 { continue }
                normal /= length
                let offset = -simd_dot(normal, pa)
                var inliers = 0
                var index = 0
                while index < Self.cellCount {
                    let depth = depths[index]
                    if depth > 0, !removed[index],
                       abs(simd_dot(normal, point(index)) + offset) < 0.03 + 0.02 * depth { inliers += 1 }
                    index += Self.planeSampleStride
                }
                if inliers > bestInliers {
                    bestInliers = inliers
                    bestNormal = normal
                    bestOffset = offset
                }
            }
            guard bestInliers * Self.planeSampleStride * 100 >= validCount * 15 else { return }

            var count = 0
            var sum: Float = 0
            var sumSquares: Float = 0
            for index in 0..<Self.cellCount {
                let depth = depths[index]
                guard depth > 0, !removed[index],
                      abs(simd_dot(bestNormal, point(index)) + bestOffset) < 0.03 + 0.02 * depth else { continue }
                count += 1
                sum += depth
                sumSquares += depth * depth
            }
            guard count > 0 else { return }
            let mean = sum / Float(count)
            let spread = max(0, sumSquares / Float(count) - mean * mean).squareRoot()
            guard mean >= 0.6, mean >= 0.85 * far || spread >= 0.3 else { return }
            for index in 0..<Self.cellCount {
                let depth = depths[index]
                if depth > 0, !removed[index],
                   abs(simd_dot(bestNormal, point(index)) + bestOffset) < 0.03 + 0.02 * depth {
                    removed[index] = true
                }
            }
        }
    }

    private func markForeground(far: Float) {
        let hasBackground = far > 1.5
        let cutoff = far - max(0.3, 0.15 * far)
        for index in 0..<Self.cellCount {
            let depth = depths[index]
            foreground[index] = depth > 0 && !removed[index] && (!hasBackground || depth < cutoff)
        }
    }

    @inline(__always)
    private func push(_ neighbour: Int, reference: Float, tolerance: Float, label: Int32, top: inout Int) {
        guard labels[neighbour] < 0, foreground[neighbour], abs(depths[neighbour] - reference) < tolerance else { return }
        labels[neighbour] = label
        stack[top] = Int32(neighbour)
        top += 1
    }

    private func findCandidates(frame: DepthFrame, width: Int, height: Int) {
        let columns = Self.columns
        let rows = Self.rows
        let cellPixels = 2 * Float(width) / Float(DepthFilter.width)
        var label: Int32 = 0
        for start in 0..<Self.cellCount where foreground[start] && labels[start] < 0 {
            var top = 1
            stack[0] = Int32(start)
            labels[start] = label
            var area = 0
            var minX = columns
            var maxX = 0
            var minY = rows
            var maxY = 0
            while top > 0 {
                top -= 1
                let index = Int(stack[top])
                members[area] = Int32(index)
                area += 1
                let x = index % columns
                let y = index / columns
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
                let depth = depths[index]
                let tolerance = 0.05 + 0.05 * depth
                if x + 1 < columns { push(index + 1, reference: depth, tolerance: tolerance, label: label, top: &top) }
                if x > 0 { push(index - 1, reference: depth, tolerance: tolerance, label: label, top: &top) }
                if y + 1 < rows { push(index + columns, reference: depth, tolerance: tolerance, label: label, top: &top) }
                if y > 0 { push(index - columns, reference: depth, tolerance: tolerance, label: label, top: &top) }
            }
            label += 1
            guard area >= Self.minimumArea, area <= Self.cellCount * 6 / 10 else { continue }

            let nearDepth = nearMedian(area: area)
            let cellMetres = nearDepth * cellPixels / frame.intrinsics.x
            guard Float(area) * cellMetres * cellMetres >= Self.minimumPhysicalArea else { continue }
            guard candidates.count < Self.maximumCandidates * 3 else { continue }
            let bounds = displayBounds(minX: minX, minY: minY, maxX: maxX, maxY: maxY, depth: nearDepth,
                                       frame: frame, width: width, height: height)
            let sensorRect = SIMD4(Float(minX) / Float(columns), Float(minY) / Float(rows),
                                   Float(maxX + 1) / Float(columns), Float(maxY + 1) / Float(rows))
            candidates.append(Candidate(area: area, depth: nearDepth, bounds: bounds,
                                        imageRect: frame.imageOrientation.mapNormalisedRect(sensorRect)))
        }
        candidates.sort { $0.area > $1.area }
        if candidates.count > Self.maximumCandidates { candidates.removeLast(candidates.count - Self.maximumCandidates) }
    }

    private func nearMedian(area: Int) -> Float {
        for bin in 0..<depthBins.count { depthBins[bin] = 0 }
        for member in 0..<area {
            depthBins[min(depthBins.count - 1, Int(depths[Int(members[member])] / Self.binWidth))] += 1
        }
        let target = max(1, area * 15 / 100)
        var running = 0
        for (bin, count) in depthBins.enumerated() {
            running += count
            if running >= target { return (Float(bin) + 0.5) * Self.binWidth }
        }
        return Float(depthBins.count) * Self.binWidth
    }

    private func displayPoint(_ cellX: Float, _ cellY: Float, depth: Float, frame: DepthFrame,
                              width: Int, height: Int) -> SIMD2<Float> {
        let px = cellX / Float(Self.columns) * Float(width)
        let py = cellY / Float(Self.rows) * Float(height)
        let k = frame.intrinsics
        let x = (px - k.z) / k.x * depth
        let y = (py - k.w) / k.y * depth
        let m = frame.basis
        return SIMD2(m.x * x + m.y * y, m.z * x + m.w * y)
    }

    private func displayBounds(minX: Int, minY: Int, maxX: Int, maxY: Int, depth: Float,
                               frame: DepthFrame, width: Int, height: Int) -> SIMD4<Float> {
        let a = displayPoint(Float(minX), Float(minY), depth: depth, frame: frame, width: width, height: height)
        let b = displayPoint(Float(maxX + 1), Float(maxY + 1), depth: depth, frame: frame, width: width, height: height)
        return SIMD4(min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y))
    }

    private static func overlap(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float {
        let width = min(a.z, b.z) - max(a.x, b.x)
        let height = min(a.w, b.w) - max(a.y, b.y)
        guard width > 0, height > 0 else { return 0 }
        let intersection = width * height
        let union = (a.z - a.x) * (a.w - a.y) + (b.z - b.x) * (b.w - b.y) - intersection
        return union > 0 ? intersection / union : 0
    }

    private func updateTracks(now: Double) {
        for index in tracks.indices { tracks[index].matched = false }
        for candidate in candidates {
            var best = -1
            var bestOverlap: Float = 0.2
            for index in tracks.indices where !tracks[index].matched {
                guard abs(tracks[index].depth - candidate.depth) < 0.35 + 0.15 * candidate.depth else { continue }
                let score = Self.overlap(tracks[index].bounds, candidate.bounds)
                if score > bestOverlap {
                    bestOverlap = score
                    best = index
                }
            }
            if best >= 0 {
                tracks[best].bounds += (candidate.bounds - tracks[best].bounds) * 0.4
                tracks[best].imageRect += (candidate.imageRect - tracks[best].imageRect) * 0.4
                tracks[best].depth += (candidate.depth - tracks[best].depth) * 0.35
                tracks[best].area = candidate.area
                tracks[best].lastSeen = now
                tracks[best].hits += 1
                tracks[best].matched = true
            } else if tracks.count < Self.maximumTracks {
                tracks.append(ClusterTrack(id: nextID, bounds: candidate.bounds, imageRect: candidate.imageRect,
                                           depth: candidate.depth, area: candidate.area, firstSeen: now, lastSeen: now, hits: 1, matched: true))
                nextID += 1
            }
        }
        tracks.removeAll { now - $0.lastSeen > Self.coastSeconds }
    }
}
