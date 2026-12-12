import Foundation
import simd

struct ScanTextureView {
    var worldToCam: simd_float4x4
    var intrinsics: SIMD4<Float>
    var basis: SIMD4<Float>
    var imageBasis: SIMD4<Float>
    var sizes: SIMD4<Float>
    var position: SIMD4<Float>
    var raster: SIMD4<Float>

    var imageSize: SIMD2<Float> { SIMD2(sizes.z, sizes.w) }

    func project(_ point: SIMD3<Float>) -> (uv: SIMD2<Float>, depth: Float)? {
        let camera = worldToCam * SIMD4<Float>(point, 1)
        guard camera.z >= 0.05 else { return nil }
        let rx = basis.x * camera.x + basis.z * camera.y
        let ry = basis.y * camera.x + basis.w * camera.y
        let px = rx * intrinsics.x / camera.z + intrinsics.z
        let py = ry * intrinsics.y / camera.z + intrinsics.w
        let centredX = px / sizes.x - 0.5
        let centredY = py / sizes.y - 0.5
        let u = imageBasis.x * centredX + imageBasis.y * centredY + 0.5
        let v = imageBasis.z * centredX + imageBasis.w * centredY + 0.5
        return (SIMD2(u, v), camera.z)
    }
}

struct ScanTextureChartParams {
    var rect: SIMD4<Float>
    var photo: SIMD4<Float>
    var fill: SIMD4<Float>
}

struct ScanTextureChart {
    var label: Int
    var triangles: [Int32]
    var origin = SIMD2<Float>.zero
    var extent = SIMD2<Float>.zero
    var axisU = SIMD3<Float>(1, 0, 0)
    var axisV = SIMD3<Float>(0, 1, 0)
    var scale: Float = 1
    var atlasOrigin = SIMD2<Int>.zero
    var atlasExtent = SIMD2<Int>.zero
    var average = SIMD3<Float>(0.5, 0.5, 0.5)
}

struct ScanTextureLayout {
    var charts: [ScanTextureChart]
    var chartOfTriangle: [Int32]
    var cornerUV: [SIMD2<Float>]
}

enum ScanTextureGeometry {
    private static let smoothingWeight: Float = 0.22
    private static let smoothingPasses = 6
    private static let candidateRatio: Float = 0.3
    private static let smallRegion = 24
    private static let photoPadding: Float = 6
    private static let unseenPadding: Float = 0.006
    private static let unseenTexelsPerMetre: Float = 2000
    private static let unseenLimit: Float = 1200
    private static let shelfGap = 2

    static func neighbours(indices: [UInt32]) -> [Int32] {
        let triangleCount = indices.count / 3
        struct Entry {
            var key: UInt64
            var slot: Int32
        }
        var entries: [Entry] = []
        entries.reserveCapacity(triangleCount * 3)
        for t in 0..<triangleCount {
            for e in 0..<3 {
                let a = indices[t * 3 + e]
                let b = indices[t * 3 + (e + 1) % 3]
                entries.append(Entry(key: UInt64(min(a, b)) << 32 | UInt64(max(a, b)), slot: Int32(t * 3 + e)))
            }
        }
        entries.sort { $0.key != $1.key ? $0.key < $1.key : $0.slot < $1.slot }
        var result = [Int32](repeating: -1, count: triangleCount * 3)
        var i = 0
        while i + 1 < entries.count {
            if entries[i].key == entries[i + 1].key {
                result[Int(entries[i].slot)] = entries[i + 1].slot / 3
                result[Int(entries[i + 1].slot)] = entries[i].slot / 3
                i += 2
            } else {
                i += 1
            }
        }
        return result
    }

    static func smoothLabels(scores: UnsafePointer<Float>, triangleCount: Int, viewCount: Int, neighbours: [Int32]) -> [Int32] {
        var labels = [Int32](repeating: -1, count: triangleCount)
        var best = [Float](repeating: 0, count: triangleCount)
        for t in 0..<triangleCount {
            for k in 0..<viewCount {
                let score = scores[t * viewCount + k]
                if score > best[t] {
                    best[t] = score
                    labels[t] = Int32(k)
                }
            }
        }
        for _ in 0..<smoothingPasses {
            for t in 0..<triangleCount where best[t] > 0 {
                var chosen = labels[t]
                var lowest = Float.greatestFiniteMagnitude
                for k in 0..<viewCount {
                    let score = scores[t * viewCount + k]
                    guard score > 0, score >= best[t] * candidateRatio else { continue }
                    var cost = 1 - score / best[t]
                    for e in 0..<3 {
                        let other = neighbours[t * 3 + e]
                        if other >= 0, labels[Int(other)] != Int32(k) { cost += smoothingWeight }
                    }
                    if cost < lowest {
                        lowest = cost
                        chosen = Int32(k)
                    }
                }
                labels[t] = chosen
            }
        }
        return labels
    }

    static func components(labels: [Int32], neighbours: [Int32]) -> (ids: [Int32], count: Int) {
        let count = labels.count
        var parent = [Int32](repeating: 0, count: count)
        for i in 0..<count { parent[i] = Int32(i) }
        func find(_ start: Int32) -> Int32 {
            var x = start
            while parent[Int(x)] != x {
                parent[Int(x)] = parent[Int(parent[Int(x)])]
                x = parent[Int(x)]
            }
            return x
        }
        for t in 0..<count {
            for e in 0..<3 {
                let other = neighbours[t * 3 + e]
                guard other >= 0, labels[Int(other)] == labels[t] else { continue }
                let a = find(Int32(t))
                let b = find(other)
                if a != b { parent[Int(a)] = b }
            }
        }
        var remap = [Int32](repeating: -1, count: count)
        var ids = [Int32](repeating: 0, count: count)
        var total = 0
        for t in 0..<count {
            let root = Int(find(Int32(t)))
            if remap[root] < 0 {
                remap[root] = Int32(total)
                total += 1
            }
            ids[t] = remap[root]
        }
        return (ids, total)
    }

    static func absorbSmallRegions(labels: inout [Int32], neighbours: [Int32], scores: UnsafePointer<Float>, viewCount: Int) {
        let grouped = components(labels: labels, neighbours: neighbours)
        var sizes = [Int](repeating: 0, count: grouped.count)
        for id in grouped.ids { sizes[Int(id)] += 1 }
        var replacements = labels
        for t in 0..<labels.count where sizes[Int(grouped.ids[t])] < smallRegion {
            var votes = [Int32: Int]()
            for e in 0..<3 {
                let other = neighbours[t * 3 + e]
                guard other >= 0 else { continue }
                let candidate = labels[Int(other)]
                guard candidate >= 0, candidate != labels[t], scores[t * viewCount + Int(candidate)] > 0 else { continue }
                votes[candidate, default: 0] += 1
            }
            if let winner = votes.max(by: { $0.value < $1.value })?.key { replacements[t] = winner }
        }
        labels = replacements
    }

    static func vertexLabels(indices: [UInt32], labels: [Int32], vertexCount: Int) -> [SIMD4<Int32>] {
        var result = [SIMD4<Int32>](repeating: SIMD4(repeating: -1), count: vertexCount)
        for t in 0..<labels.count where labels[t] >= 0 {
            for k in 0..<3 {
                let v = Int(indices[t * 3 + k])
                var set = result[v]
                if set.x == labels[t] || set.y == labels[t] || set.z == labels[t] || set.w == labels[t] { continue }
                if set.x < 0 { set.x = labels[t] } else if set.y < 0 { set.y = labels[t] } else if set.z < 0 { set.z = labels[t] } else if set.w < 0 { set.w = labels[t] }
                result[v] = set
            }
        }
        return result
    }

    static func seamSamples(mesh: ScanMesh, labels: [Int32], neighbours: [Int32], limit: Int) -> (positions: [SIMD4<Float>], pairs: [SIMD2<Int32>]) {
        var positions: [SIMD4<Float>] = []
        var pairs: [SIMD2<Int32>] = []
        for t in 0..<labels.count where labels[t] >= 0 {
            for e in 0..<3 {
                let other = Int(neighbours[t * 3 + e])
                guard other > t, labels[other] >= 0, labels[other] != labels[t] else { continue }
                let a = mesh.positions[Int(mesh.indices[t * 3 + e])]
                let b = mesh.positions[Int(mesh.indices[t * 3 + (e + 1) % 3])]
                for fraction in [Float(0.2), 0.5, 0.8] {
                    positions.append(SIMD4(a + (b - a) * fraction, 0))
                    pairs.append(SIMD2(labels[t], labels[other]))
                }
            }
        }
        guard positions.count > limit else { return (positions, pairs) }
        let stride = positions.count / limit + 1
        let keep = Array(Swift.stride(from: 0, to: positions.count, by: stride))
        return (keep.map { positions[$0] }, keep.map { pairs[$0] })
    }

    static func solveGains(colours: [SIMD4<Float>], pairs: [SIMD2<Int32>], viewCount: Int) -> [SIMD4<Float>] {
        var logGains = [SIMD3<Float>](repeating: .zero, count: viewCount)
        let prior: Float = 0.4
        let limit: Float = 0.4
        var usable: [Int] = []
        for i in 0..<pairs.count {
            let a = colours[i * 2]
            let b = colours[i * 2 + 1]
            guard a.w > 0.5, b.w > 0.5 else { continue }
            let low = min(min(a.x, a.y), min(a.z, b.x), min(b.y, b.z))
            let high = max(max(a.x, a.y), max(a.z, b.x), max(b.y, b.z))
            if low > 0.04, high < 0.96 { usable.append(i) }
        }
        guard !usable.isEmpty else { return [SIMD4<Float>](repeating: SIMD4(1, 1, 1, 1), count: viewCount) }
        for _ in 0..<40 {
            var numerator = [SIMD3<Float>](repeating: .zero, count: viewCount)
            var denominator = [Float](repeating: prior, count: viewCount)
            for i in usable {
                let first = Int(pairs[i].x)
                let second = Int(pairs[i].y)
                let a = colours[i * 2]
                let b = colours[i * 2 + 1]
                let logA = SIMD3<Float>(log(a.x), log(a.y), log(a.z))
                let logB = SIMD3<Float>(log(b.x), log(b.y), log(b.z))
                numerator[first] += logGains[second] + logB - logA
                denominator[first] += 1
                numerator[second] += logGains[first] + logA - logB
                denominator[second] += 1
            }
            for v in 0..<viewCount {
                logGains[v] = simd_clamp(numerator[v] / denominator[v], SIMD3(repeating: -limit), SIMD3(repeating: limit))
            }
        }
        return logGains.map { SIMD4(exp($0.x), exp($0.y), exp($0.z), 1) }
    }

    static func layout(mesh: ScanMesh, labels: [Int32], neighbours: [Int32], views: [ScanTextureView], atlas: Int) -> ScanTextureLayout? {
        let grouped = components(labels: labels, neighbours: neighbours)
        var charts = (0..<grouped.count).map { _ in ScanTextureChart(label: -1, triangles: []) }
        for t in 0..<labels.count {
            let id = Int(grouped.ids[t])
            charts[id].label = Int(labels[t])
            charts[id].triangles.append(Int32(t))
        }
        var cornerSource = [SIMD2<Float>](repeating: .zero, count: labels.count * 3)
        for c in 0..<charts.count {
            prepare(&charts[c], mesh: mesh, views: views, source: &cornerSource)
        }

        var baseArea: Float = 0
        for chart in charts { baseArea += chart.extent.x * chart.extent.y * baseScale(chart) * baseScale(chart) }
        var scale = min(1, (0.55 * Float(atlas * atlas) / max(baseArea, 1)).squareRoot())
        for _ in 0..<40 {
            var sizes: [SIMD2<Int>] = []
            sizes.reserveCapacity(charts.count)
            for index in 0..<charts.count {
                charts[index].scale = chartScale(charts[index], scale: scale)
                sizes.append(SIMD2(Int((charts[index].extent.x * charts[index].scale).rounded(.up)) + 1,
                                   Int((charts[index].extent.y * charts[index].scale).rounded(.up)) + 1))
            }
            if let origins = pack(sizes: sizes, atlas: atlas) {
                for index in 0..<charts.count {
                    charts[index].atlasOrigin = origins[index]
                    charts[index].atlasExtent = sizes[index]
                }
                return finish(charts: charts, count: labels.count, source: cornerSource)
            }
            scale *= 0.93
        }
        return nil
    }

    private static func finish(charts: [ScanTextureChart], count: Int, source: [SIMD2<Float>]) -> ScanTextureLayout {
        var chartOfTriangle = [Int32](repeating: 0, count: count)
        var corners = [SIMD2<Float>](repeating: .zero, count: count * 3)
        for (index, chart) in charts.enumerated() {
            let origin = SIMD2<Float>(Float(chart.atlasOrigin.x), Float(chart.atlasOrigin.y))
            for t in chart.triangles {
                chartOfTriangle[Int(t)] = Int32(index)
                for k in 0..<3 {
                    corners[Int(t) * 3 + k] = (source[Int(t) * 3 + k] - chart.origin) * chart.scale + origin
                }
            }
        }
        return ScanTextureLayout(charts: charts, chartOfTriangle: chartOfTriangle, cornerUV: corners)
    }

    private static func baseScale(_ chart: ScanTextureChart) -> Float {
        chart.label >= 0 ? 1 : unseenTexelsPerMetre
    }

    private static func chartScale(_ chart: ScanTextureChart, scale: Float) -> Float {
        var result = baseScale(chart) * scale
        if chart.label < 0 {
            let longest = max(chart.extent.x, chart.extent.y) * result
            if longest > unseenLimit { result *= unseenLimit / longest }
        }
        return max(result, 0.001)
    }

    private static func prepare(_ chart: inout ScanTextureChart, mesh: ScanMesh, views: [ScanTextureView], source: inout [SIMD2<Float>]) {
        if chart.label < 0 {
            var normal = SIMD3<Float>.zero
            var colour = SIMD3<Float>.zero
            for t in chart.triangles {
                for k in 0..<3 {
                    let vertex = Int(mesh.indices[Int(t) * 3 + k])
                    normal += mesh.normals[vertex]
                    let rgba = mesh.colours[vertex]
                    colour += SIMD3(Float(rgba.x), Float(rgba.y), Float(rgba.z))
                }
            }
            colour /= Float(chart.triangles.count * 3) * 255
            chart.average = colour
            let length = simd_length(normal)
            normal = length > 1e-6 ? normal / length : SIMD3(0, 1, 0)
            let helper = abs(normal.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            chart.axisU = simd_normalize(simd_cross(helper, normal))
            chart.axisV = simd_cross(normal, chart.axisU)
        }
        var low = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var high = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
        for t in chart.triangles {
            for k in 0..<3 {
                let point = mesh.positions[Int(mesh.indices[Int(t) * 3 + k])]
                let coordinate: SIMD2<Float>
                if chart.label >= 0 {
                    let view = views[chart.label]
                    let projected = view.project(point)?.uv ?? .zero
                    coordinate = simd_clamp(projected * view.imageSize, SIMD2<Float>.zero, view.imageSize)
                } else {
                    coordinate = SIMD2(simd_dot(point, chart.axisU), simd_dot(point, chart.axisV))
                }
                source[Int(t) * 3 + k] = coordinate
                low = simd_min(low, coordinate)
                high = simd_max(high, coordinate)
            }
        }
        if chart.label >= 0 {
            let size = views[chart.label].imageSize
            low = simd_max(low - SIMD2<Float>(repeating: photoPadding), SIMD2<Float>.zero)
            high = simd_min(high + SIMD2(repeating: photoPadding), size)
        } else {
            low -= SIMD2(repeating: unseenPadding)
            high += SIMD2(repeating: unseenPadding)
        }
        chart.origin = low
        chart.extent = simd_max(high - low, SIMD2(repeating: 1e-4))
    }

    private static func pack(sizes: [SIMD2<Int>], atlas: Int) -> [SIMD2<Int>]? {
        let order = sizes.indices.sorted { sizes[$0].y != sizes[$1].y ? sizes[$0].y > sizes[$1].y : sizes[$0].x > sizes[$1].x }
        var origins = [SIMD2<Int>](repeating: .zero, count: sizes.count)
        var x = 0
        var y = 0
        var rowHeight = 0
        for index in order {
            let width = sizes[index].x + shelfGap
            let height = sizes[index].y + shelfGap
            if width > atlas || height > atlas { return nil }
            if x + width > atlas {
                x = 0
                y += rowHeight
                rowHeight = 0
            }
            if y + height > atlas { return nil }
            origins[index] = SIMD2(x, y)
            x += width
            rowHeight = max(rowHeight, height)
        }
        return origins
    }
}
