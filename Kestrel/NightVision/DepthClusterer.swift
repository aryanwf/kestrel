import Foundation
import simd

struct DepthCluster: Equatable {
    var id: Int
    var bounds: SIMD4<Float>
    var depth: Float
    var area: Int

    var centre: SIMD3<Float> {
        SIMD3((bounds.x + bounds.z) / 2, (bounds.y + bounds.w) / 2, depth)
    }
}

struct DepthAnalysis {
    var clusters: [DepthCluster] = []
    var outlineCount = 0
    var nearest: Float?
    var validFraction: Float = 0
}

final class DepthClusterer {
    static let gridWidth = 80
    static let gridHeight = 60

    private let gw = DepthClusterer.gridWidth
    private let gh = DepthClusterer.gridHeight
    private let cellCount = DepthClusterer.gridWidth * DepthClusterer.gridHeight

    private var depths: [Float]
    private var labels: [Int32]
    private var boundary: [Bool]
    private var stack: [Int32]
    private var histogram = [Int](repeating: 0, count: 90)
    private var previous: [DepthCluster] = []
    private var nextID = 1

    private static let minArea = 10
    private static let maxClusters = 4
    private static let maxOutlinePerCluster = 420

    init() {
        let count = DepthClusterer.gridWidth * DepthClusterer.gridHeight
        depths = [Float](repeating: 0, count: count)
        labels = [Int32](repeating: -1, count: count)
        boundary = [Bool](repeating: false, count: count)
        stack = [Int32](repeating: 0, count: count)
    }

    private struct Candidate {
        var label: Int32
        var area: Int
        var depthSum: Float
        var minX: Int
        var maxX: Int
        var minY: Int
        var maxY: Int
    }

    func analyse(base: UnsafeRawPointer, rowBytes: Int, width: Int, height: Int, isHalf: Bool,
                 frame: DepthFrame, outline: UnsafeMutablePointer<SIMD4<Float>>, outlineCapacity: Int) -> DepthAnalysis {
        let minRange = NightVisionSupport.minRangeMetres
        let maxRange = NightVisionSupport.maxRangeMetres
        let blockW = max(1, width / gw)
        let blockH = max(1, height / gh)
        let strideX = max(1, blockW / 2)
        let strideY = max(1, blockH / 2)

        for i in 0..<histogram.count { histogram[i] = 0 }
        var validCells = 0
        for gy in 0..<gh {
            for gx in 0..<gw {
                var sum: Float = 0
                var samples = 0
                var sy = 0
                while sy < blockH {
                    let y = min(height - 1, gy * blockH + sy)
                    let row = base.advanced(by: y * rowBytes)
                    var sx = 0
                    while sx < blockW {
                        let x = min(width - 1, gx * blockW + sx)
                        let value: Float = isHalf
                            ? Float(row.load(fromByteOffset: x * 2, as: Float16.self))
                            : row.load(fromByteOffset: x * 4, as: Float.self)
                        if value.isFinite, value > minRange, value < maxRange {
                            sum += value
                            samples += 1
                        }
                        sx += strideX
                    }
                    sy += strideY
                }
                let index = gy * gw + gx
                if samples >= 2 {
                    let mean = sum / Float(samples)
                    depths[index] = mean
                    histogram[min(histogram.count - 1, Int(mean / 0.05))] += 1
                    validCells += 1
                } else {
                    depths[index] = 0
                }
                labels[index] = -1
                boundary[index] = false
            }
        }

        var result = DepthAnalysis()
        result.validFraction = Float(validCells) / Float(cellCount)
        if validCells >= cellCount / 200 {
            let target = max(1, validCells * 15 / 1000)
            var running = 0
            for (bin, count) in histogram.enumerated() {
                running += count
                if running >= target {
                    result.nearest = (Float(bin) + 0.5) * 0.05
                    break
                }
            }
        }

        let candidates = findCandidates()
        var chosen: [(candidate: Candidate, cluster: DepthCluster)] = []
        for candidate in candidates {
            let meanDepth = candidate.depthSum / Float(candidate.area)
            chosen.append((candidate, DepthCluster(
                id: 0, bounds: displayBounds(candidate, depth: meanDepth, frame: frame, width: width, height: height),
                depth: meanDepth, area: candidate.area)))
        }
        assignIDs(&chosen)

        var written = 0
        for entry in chosen {
            written += emitOutline(entry.candidate, frame: frame, width: width, height: height,
                                   into: outline, offset: written, capacity: outlineCapacity)
        }
        result.clusters = chosen.map { $0.cluster }
        result.outlineCount = written
        previous = result.clusters
        return result
    }

    private func findCandidates() -> [Candidate] {
        var found: [Candidate] = []
        var label: Int32 = 0
        let maxArea = cellCount / 2
        for start in 0..<cellCount where depths[start] > 0 && labels[start] < 0 {
            var candidate = Candidate(label: label, area: 0, depthSum: 0, minX: gw, maxX: 0, minY: gh, maxY: 0)
            var top = 0
            stack[0] = Int32(start)
            top = 1
            labels[start] = label
            while top > 0 {
                top -= 1
                let i = Int(stack[top])
                let x = i % gw
                let y = i / gw
                let d = depths[i]
                candidate.area += 1
                candidate.depthSum += d
                candidate.minX = min(candidate.minX, x)
                candidate.maxX = max(candidate.maxX, x)
                candidate.minY = min(candidate.minY, y)
                candidate.maxY = max(candidate.maxY, y)
                let tolerance = 0.035 + 0.03 * d
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = x + dx
                    let ny = y + dy
                    guard nx >= 0, ny >= 0, nx < gw, ny < gh else { continue }
                    let j = ny * gw + nx
                    guard labels[j] < 0, depths[j] > 0, abs(depths[j] - d) < tolerance else { continue }
                    labels[j] = label
                    stack[top] = Int32(j)
                    top += 1
                }
            }
            let meanDepth = candidate.depthSum / Float(candidate.area)
            let spanX = Float(candidate.maxX - candidate.minX + 1) / Float(gw)
            let spanY = Float(candidate.maxY - candidate.minY + 1) / Float(gh)
            let isBackdrop = spanX > 0.85 && spanY > 0.85 && meanDepth > 1.2
            if candidate.area >= Self.minArea, candidate.area <= maxArea, !isBackdrop {
                found.append(candidate)
            }
            label += 1
        }
        found.sort { $0.area > $1.area }
        return Array(found.prefix(Self.maxClusters))
    }

    private func cellPoint(_ cx: Float, _ cy: Float, depth: Float, frame: DepthFrame, width: Int, height: Int) -> SIMD3<Float> {
        let px = cx / Float(gw) * Float(width)
        let py = cy / Float(gh) * Float(height)
        let k = frame.intrinsics
        let x = (px - k.z) / k.x * depth
        let y = (py - k.w) / k.y * depth
        let m = frame.basis
        return SIMD3(m.x * x + m.y * y, m.z * x + m.w * y, depth)
    }

    private func displayBounds(_ candidate: Candidate, depth: Float, frame: DepthFrame, width: Int, height: Int) -> SIMD4<Float> {
        let corners = [
            cellPoint(Float(candidate.minX), Float(candidate.minY), depth: depth, frame: frame, width: width, height: height),
            cellPoint(Float(candidate.maxX + 1), Float(candidate.minY), depth: depth, frame: frame, width: width, height: height),
            cellPoint(Float(candidate.minX), Float(candidate.maxY + 1), depth: depth, frame: frame, width: width, height: height),
            cellPoint(Float(candidate.maxX + 1), Float(candidate.maxY + 1), depth: depth, frame: frame, width: width, height: height),
        ]
        let xs = corners.map { $0.x }
        let ys = corners.map { $0.y }
        return SIMD4(xs.min() ?? 0, ys.min() ?? 0, xs.max() ?? 0, ys.max() ?? 0)
    }

    private func assignIDs(_ chosen: inout [(candidate: Candidate, cluster: DepthCluster)]) {
        var free = previous
        for index in chosen.indices {
            let centre = chosen[index].cluster.centre
            var best: Int?
            var bestDistance: Float = 0.3
            for (slot, old) in free.enumerated() {
                let distance = simd_distance(old.centre, centre)
                if distance < bestDistance {
                    bestDistance = distance
                    best = slot
                }
            }
            if let best {
                chosen[index].cluster.id = free[best].id
                free.remove(at: best)
            } else {
                chosen[index].cluster.id = nextID
                nextID += 1
            }
        }
    }

    private func emitOutline(_ candidate: Candidate, frame: DepthFrame, width: Int, height: Int,
                             into outline: UnsafeMutablePointer<SIMD4<Float>>, offset: Int, capacity: Int) -> Int {
        var edgeCells = 0
        for y in candidate.minY...candidate.maxY {
            for x in candidate.minX...candidate.maxX {
                let i = y * gw + x
                guard labels[i] == candidate.label else { continue }
                var isEdge = x == 0 || y == 0 || x == gw - 1 || y == gh - 1
                if !isEdge {
                    isEdge = labels[i - 1] != candidate.label || labels[i + 1] != candidate.label
                        || labels[i - gw] != candidate.label || labels[i + gw] != candidate.label
                }
                boundary[i] = isEdge
                if isEdge { edgeCells += 1 }
            }
        }
        let step = 1 + edgeCells / Self.maxOutlinePerCluster
        var emitted = 0
        var seen = 0
        for y in candidate.minY...candidate.maxY {
            for x in candidate.minX...candidate.maxX {
                let i = y * gw + x
                guard boundary[i] else { continue }
                seen += 1
                guard seen % step == 0, offset + emitted < capacity else { continue }
                let point = cellPoint(Float(x) + 0.5, Float(y) + 0.5, depth: depths[i], frame: frame, width: width, height: height)
                outline[offset + emitted] = SIMD4(point.x, point.y, point.z, Float(i & 255) / 255)
                emitted += 1
            }
        }
        return emitted
    }
}
