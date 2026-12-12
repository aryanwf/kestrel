import Foundation
import simd

struct ScanMesh {
    var positions: [SIMD3<Float>]
    var normals: [SIMD3<Float>]
    var colours: [SIMD4<UInt8>]
    var indices: [UInt32]
    var uvs: [SIMD2<Float>] = []

    var vertexCount: Int { positions.count }
    var triangleCount: Int { indices.count / 3 }

    var bounds: (low: SIMD3<Float>, high: SIMD3<Float>) {
        guard var low = positions.first else { return (.zero, .zero) }
        var high = low
        for p in positions {
            low = simd_min(low, p)
            high = simd_max(high, p)
        }
        return (low, high)
    }

    var dimensions: SIMD3<Float> {
        let box = bounds
        return box.high - box.low
    }
}

extension ScanMesh {
    private static let magic: UInt32 = 0x4E43_534B

    func encoded() -> Data {
        var data = Data()
        var header: [UInt32] = [Self.magic, uvs.isEmpty ? 1 : 2, UInt32(vertexCount), UInt32(indices.count)]
        data.append(Data(bytes: &header, count: 16))
        var floats = [Float](repeating: 0, count: vertexCount * 6)
        for i in 0..<vertexCount {
            floats[i * 3] = positions[i].x
            floats[i * 3 + 1] = positions[i].y
            floats[i * 3 + 2] = positions[i].z
            floats[vertexCount * 3 + i * 3] = normals[i].x
            floats[vertexCount * 3 + i * 3 + 1] = normals[i].y
            floats[vertexCount * 3 + i * 3 + 2] = normals[i].z
        }
        floats.withUnsafeBytes { data.append(contentsOf: $0) }
        var bytes = [UInt8](repeating: 0, count: vertexCount * 4)
        for i in 0..<vertexCount {
            bytes[i * 4] = colours[i].x
            bytes[i * 4 + 1] = colours[i].y
            bytes[i * 4 + 2] = colours[i].z
            bytes[i * 4 + 3] = colours[i].w
        }
        data.append(contentsOf: bytes)
        indices.withUnsafeBytes { data.append(contentsOf: $0) }
        if !uvs.isEmpty {
            var coordinates = [Float](repeating: 0, count: vertexCount * 2)
            for i in 0..<vertexCount {
                coordinates[i * 2] = uvs[i].x
                coordinates[i * 2 + 1] = uvs[i].y
            }
            coordinates.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    init?(data: Data) {
        guard data.count >= 16 else { return nil }
        var header = [UInt32](repeating: 0, count: 4)
        header.withUnsafeMutableBytes { data.copyBytes(to: $0, from: 0..<16) }
        guard header[0] == Self.magic else { return nil }
        let vertexCount = Int(header[2])
        let indexCount = Int(header[3])
        let floatBytes = vertexCount * 6 * 4
        let hasUVs = header[1] == 2
        guard data.count >= 16 + floatBytes + vertexCount * 4 + indexCount * 4 + (hasUVs ? vertexCount * 8 : 0) else { return nil }
        var floats = [Float](repeating: 0, count: vertexCount * 6)
        floats.withUnsafeMutableBytes { data.copyBytes(to: $0, from: 16..<(16 + floatBytes)) }
        var bytes = [UInt8](repeating: 0, count: vertexCount * 4)
        let colourStart = 16 + floatBytes
        bytes.withUnsafeMutableBytes { data.copyBytes(to: $0, from: colourStart..<(colourStart + vertexCount * 4)) }
        var indices = [UInt32](repeating: 0, count: indexCount)
        let indexStart = colourStart + vertexCount * 4
        indices.withUnsafeMutableBytes { data.copyBytes(to: $0, from: indexStart..<(indexStart + indexCount * 4)) }
        positions = (0..<vertexCount).map { SIMD3(floats[$0 * 3], floats[$0 * 3 + 1], floats[$0 * 3 + 2]) }
        normals = (0..<vertexCount).map {
            SIMD3(floats[vertexCount * 3 + $0 * 3], floats[vertexCount * 3 + $0 * 3 + 1], floats[vertexCount * 3 + $0 * 3 + 2])
        }
        colours = (0..<vertexCount).map { SIMD4(bytes[$0 * 4], bytes[$0 * 4 + 1], bytes[$0 * 4 + 2], bytes[$0 * 4 + 3]) }
        self.indices = indices
        if hasUVs {
            var coordinates = [Float](repeating: 0, count: vertexCount * 2)
            let uvStart = indexStart + indexCount * 4
            coordinates.withUnsafeMutableBytes { data.copyBytes(to: $0, from: uvStart..<(uvStart + vertexCount * 8)) }
            uvs = (0..<vertexCount).map { SIMD2(coordinates[$0 * 2], coordinates[$0 * 2 + 1]) }
        }
    }
}

struct ScanProcessedMesh {
    let mesh: ScanMesh
    let volumeToModel: simd_float4x4
}

enum ScanMeshProcessor {
    static let targetTriangles = 200_000
    private static let smoothingPasses = 6
    private static let shrinkFactor: Float = 0.5
    private static let inflateFactor: Float = -0.53

    static func process(_ raw: ScanRawMesh, gravityDown: SIMD3<Float>?, voxelSize: Float, headSpace: Bool = false) -> ScanProcessedMesh? {
        let count = raw.positions.count / 3
        guard count > 0, raw.indices.count >= 3 else { return nil }
        var mesh = ScanMesh(
            positions: (0..<count).map { SIMD3(raw.positions[$0 * 3], raw.positions[$0 * 3 + 1], raw.positions[$0 * 3 + 2]) },
            normals: (0..<count).map { SIMD3(raw.normals[$0 * 3], raw.normals[$0 * 3 + 1], raw.normals[$0 * 3 + 2]) },
            colours: (0..<count).map { SIMD4(raw.colours[$0 * 4], raw.colours[$0 * 4 + 1], raw.colours[$0 * 4 + 2], raw.colours[$0 * 4 + 3]) },
            indices: raw.indices)
        mesh = largestComponent(mesh)
        guard mesh.triangleCount > 0 else { return nil }
        smooth(&mesh)
        var cell = voxelSize * 1.5
        var attempts = 0
        while mesh.triangleCount > targetTriangles, attempts < 12 {
            mesh = cluster(mesh, cell: cell)
            cell *= 1.2
            attempts += 1
        }
        guard mesh.triangleCount > 0 else { return nil }
        recomputeNormals(&mesh)
        let transform = headSpace ? centreOnFloor(&mesh) : orient(&mesh, gravityDown: gravityDown)
        return ScanProcessedMesh(mesh: mesh, volumeToModel: transform)
    }

    private static func largestComponent(_ mesh: ScanMesh) -> ScanMesh {
        let n = mesh.vertexCount
        var parent = [Int32](repeating: 0, count: n)
        for i in 0..<n { parent[i] = Int32(i) }
        func find(_ start: Int32) -> Int32 {
            var x = start
            while parent[Int(x)] != x {
                parent[Int(x)] = parent[Int(parent[Int(x)])]
                x = parent[Int(x)]
            }
            return x
        }
        var t = 0
        while t + 2 < mesh.indices.count {
            let a = find(Int32(mesh.indices[t]))
            let b = find(Int32(mesh.indices[t + 1]))
            let c = find(Int32(mesh.indices[t + 2]))
            if a != b { parent[Int(a)] = b }
            let root = find(b)
            if c != root { parent[Int(c)] = root }
            t += 3
        }
        var triangleCounts = [Int32: Int]()
        t = 0
        while t + 2 < mesh.indices.count {
            triangleCounts[find(Int32(mesh.indices[t])), default: 0] += 1
            t += 3
        }
        guard let best = triangleCounts.max(by: { $0.value < $1.value })?.key else { return mesh }
        var remap = [Int32](repeating: -1, count: n)
        var result = ScanMesh(positions: [], normals: [], colours: [], indices: [])
        t = 0
        while t + 2 < mesh.indices.count {
            if find(Int32(mesh.indices[t])) == best {
                for k in 0..<3 {
                    let old = Int(mesh.indices[t + k])
                    if remap[old] < 0 {
                        remap[old] = Int32(result.positions.count)
                        result.positions.append(mesh.positions[old])
                        result.normals.append(mesh.normals[old])
                        result.colours.append(mesh.colours[old])
                    }
                    result.indices.append(UInt32(remap[old]))
                }
            }
            t += 3
        }
        return result
    }

    private static func smooth(_ mesh: inout ScanMesh) {
        let n = mesh.vertexCount
        var offsets = [Int32](repeating: 0, count: n + 1)
        var t = 0
        while t + 2 < mesh.indices.count {
            for k in 0..<3 { offsets[Int(mesh.indices[t + k]) + 1] += 2 }
            t += 3
        }
        for i in 0..<n { offsets[i + 1] += offsets[i] }
        var neighbours = [Int32](repeating: 0, count: Int(offsets[n]))
        var cursor = Array(offsets[0..<n])
        t = 0
        while t + 2 < mesh.indices.count {
            for k in 0..<3 {
                let a = Int(mesh.indices[t + k])
                let b = mesh.indices[t + (k + 1) % 3]
                let c = mesh.indices[t + (k + 2) % 3]
                neighbours[Int(cursor[a])] = Int32(b)
                neighbours[Int(cursor[a]) + 1] = Int32(c)
                cursor[a] += 2
            }
            t += 3
        }
        var current = mesh.positions
        var next = current
        for _ in 0..<smoothingPasses {
            for factor in [shrinkFactor, inflateFactor] {
                for i in 0..<n {
                    let start = Int(offsets[i])
                    let end = Int(offsets[i + 1])
                    guard end > start else { continue }
                    var sum = SIMD3<Float>.zero
                    for k in start..<end { sum += current[Int(neighbours[k])] }
                    let average = sum / Float(end - start)
                    next[i] = current[i] + (average - current[i]) * factor
                }
                swap(&current, &next)
            }
        }
        mesh.positions = current
    }

    static func decimated(_ mesh: ScanMesh, maxTriangles: Int) -> ScanMesh {
        guard mesh.triangleCount > maxTriangles else { return withoutUnusedVertices(mesh) }
        var cell = sqrt(surfaceArea(mesh) * 2 / Float(maxTriangles))
        var result = mesh
        var attempts = 0
        while result.triangleCount > maxTriangles, attempts < 30 {
            result = cluster(mesh, cell: cell)
            cell *= 1.06
            attempts += 1
        }
        guard result.triangleCount > 0 else { return withoutUnusedVertices(mesh) }
        recomputeNormals(&result)
        return withoutUnusedVertices(result)
    }

    private static func surfaceArea(_ mesh: ScanMesh) -> Float {
        var area: Float = 0
        var t = 0
        while t + 2 < mesh.indices.count {
            let a = mesh.positions[Int(mesh.indices[t])]
            let b = mesh.positions[Int(mesh.indices[t + 1])]
            let c = mesh.positions[Int(mesh.indices[t + 2])]
            area += simd_length(simd_cross(b - a, c - a)) * 0.5
            t += 3
        }
        return max(area, 1e-6)
    }

    private static func withoutUnusedVertices(_ mesh: ScanMesh) -> ScanMesh {
        var remap = [Int32](repeating: -1, count: mesh.vertexCount)
        var result = ScanMesh(positions: [], normals: [], colours: [], indices: [])
        result.indices.reserveCapacity(mesh.indices.count)
        for index in mesh.indices {
            let old = Int(index)
            if remap[old] < 0 {
                remap[old] = Int32(result.positions.count)
                result.positions.append(mesh.positions[old])
                result.normals.append(mesh.normals[old])
                result.colours.append(mesh.colours[old])
            }
            result.indices.append(UInt32(remap[old]))
        }
        return result
    }

    private static func cluster(_ mesh: ScanMesh, cell: Float) -> ScanMesh {
        let n = mesh.vertexCount
        var keyToCluster = [Int64: Int32](minimumCapacity: n / 2)
        var assignment = [Int32](repeating: 0, count: n)
        var sums: [SIMD3<Float>] = []
        var colourSums: [SIMD3<Float>] = []
        var counts: [Float] = []
        for i in 0..<n {
            let p = mesh.positions[i] / cell
            let key = (Int64(floor(p.x)) &+ 1_048_576) << 42 | (Int64(floor(p.y)) &+ 1_048_576) << 21 | (Int64(floor(p.z)) &+ 1_048_576)
            if let existing = keyToCluster[key] {
                assignment[i] = existing
                sums[Int(existing)] += mesh.positions[i]
                colourSums[Int(existing)] += SIMD3(Float(mesh.colours[i].x), Float(mesh.colours[i].y), Float(mesh.colours[i].z))
                counts[Int(existing)] += 1
            } else {
                let id = Int32(sums.count)
                keyToCluster[key] = id
                assignment[i] = id
                sums.append(mesh.positions[i])
                colourSums.append(SIMD3(Float(mesh.colours[i].x), Float(mesh.colours[i].y), Float(mesh.colours[i].z)))
                counts.append(1)
            }
        }
        var result = ScanMesh(positions: [], normals: [], colours: [], indices: [])
        result.positions = (0..<sums.count).map { sums[$0] / counts[$0] }
        result.normals = [SIMD3<Float>](repeating: SIMD3(0, 1, 0), count: sums.count)
        result.colours = (0..<sums.count).map {
            let c = colourSums[$0] / counts[$0]
            return SIMD4(UInt8(min(255, max(0, c.x))), UInt8(min(255, max(0, c.y))), UInt8(min(255, max(0, c.z))), 255)
        }
        var t = 0
        while t + 2 < mesh.indices.count {
            let a = assignment[Int(mesh.indices[t])]
            let b = assignment[Int(mesh.indices[t + 1])]
            let c = assignment[Int(mesh.indices[t + 2])]
            if a != b, b != c, a != c { result.indices.append(contentsOf: [UInt32(a), UInt32(b), UInt32(c)]) }
            t += 3
        }
        return result
    }

    static func recomputeNormals(_ mesh: inout ScanMesh) {
        var normals = [SIMD3<Float>](repeating: .zero, count: mesh.vertexCount)
        var t = 0
        while t + 2 < mesh.indices.count {
            let a = Int(mesh.indices[t])
            let b = Int(mesh.indices[t + 1])
            let c = Int(mesh.indices[t + 2])
            let face = simd_cross(mesh.positions[b] - mesh.positions[a], mesh.positions[c] - mesh.positions[a])
            normals[a] += face
            normals[b] += face
            normals[c] += face
            t += 3
        }
        for i in 0..<normals.count {
            let length = simd_length(normals[i])
            normals[i] = length > 1e-12 ? normals[i] / length : SIMD3(0, 1, 0)
        }
        mesh.normals = normals
    }

    private static func orient(_ mesh: inout ScanMesh, gravityDown: SIMD3<Float>?) -> simd_float4x4 {
        let down = gravityDown.map { simd_normalize($0) } ?? SIMD3<Float>(0, 1, 0)
        let align = simd_quatf(from: down, to: SIMD3(0, 1, 0))
        func transform(_ v: SIMD3<Float>) -> SIMD3<Float> {
            let rotated = align.act(v)
            return SIMD3(rotated.x, -rotated.y, -rotated.z)
        }
        for i in 0..<mesh.vertexCount {
            mesh.positions[i] = transform(mesh.positions[i])
            mesh.normals[i] = transform(mesh.normals[i])
        }
        let flip = simd_float4x4(diagonal: SIMD4(1, -1, -1, 1))
        return centreOnFloor(&mesh) * flip * simd_matrix4x4(align)
    }

    private static func centreOnFloor(_ mesh: inout ScanMesh) -> simd_float4x4 {
        let box = mesh.bounds
        let shift = SIMD3((box.low.x + box.high.x) / 2, box.low.y, (box.low.z + box.high.z) / 2)
        for i in 0..<mesh.vertexCount { mesh.positions[i] -= shift }
        return simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(-shift.x, -shift.y, -shift.z, 1)))
    }
}
