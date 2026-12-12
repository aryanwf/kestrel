import Foundation
import ModelIO
import UIKit
import simd

enum ScanExportFormat: String, CaseIterable, Identifiable {
    case usdz
    case obj
    case ply

    var id: String { rawValue }

    var title: String {
        switch self {
        case .usdz: return "USDZ"
        case .obj: return "OBJ with MTL"
        case .ply: return "PLY"
        }
    }
}

enum ScanExportError: Error {
    case failed
}

enum ScanExporter {
    static func export(_ mesh: ScanMesh, name: String, format: ScanExportFormat) throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ScanExports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = fileName(name)
        switch format {
        case .ply:
            let url = folder.appendingPathComponent(base + ".ply")
            try plyData(mesh).write(to: url)
            return [url]
        case .obj:
            let objURL = folder.appendingPathComponent(base + ".obj")
            let mtlURL = folder.appendingPathComponent(base + ".mtl")
            try objText(mesh, materialFile: base + ".mtl").write(to: objURL, atomically: true, encoding: .utf8)
            try "newmtl scan\nKd 1.0 1.0 1.0\nKa 0.0 0.0 0.0\nKs 0.0 0.0 0.0\nillum 1\n"
                .write(to: mtlURL, atomically: true, encoding: .utf8)
            return [objURL, mtlURL]
        case .usdz:
            return [try usdz(mesh, base: base, folder: folder)]
        }
    }

    static func fileName(_ name: String) -> String {
        let allowed = name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" ? Character($0) : "-" }
        let cleaned = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? "Scan" : cleaned
    }

    private static func append<T>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
    }

    static func plyData(_ mesh: ScanMesh) -> Data {
        let header = "ply\nformat binary_little_endian 1.0\nelement vertex \(mesh.vertexCount)\n"
            + "property float x\nproperty float y\nproperty float z\n"
            + "property float nx\nproperty float ny\nproperty float nz\n"
            + "property uchar red\nproperty uchar green\nproperty uchar blue\n"
            + "element face \(mesh.triangleCount)\nproperty list uchar int vertex_indices\nend_header\n"
        var data = Data(header.utf8)
        data.reserveCapacity(data.count + mesh.vertexCount * 27 + mesh.triangleCount * 13)
        for i in 0..<mesh.vertexCount {
            append(mesh.positions[i].x, to: &data)
            append(mesh.positions[i].y, to: &data)
            append(mesh.positions[i].z, to: &data)
            append(mesh.normals[i].x, to: &data)
            append(mesh.normals[i].y, to: &data)
            append(mesh.normals[i].z, to: &data)
            data.append(contentsOf: [mesh.colours[i].x, mesh.colours[i].y, mesh.colours[i].z])
        }
        var t = 0
        while t + 2 < mesh.indices.count {
            data.append(UInt8(3))
            append(Int32(mesh.indices[t]), to: &data)
            append(Int32(mesh.indices[t + 1]), to: &data)
            append(Int32(mesh.indices[t + 2]), to: &data)
            t += 3
        }
        return data
    }

    static func pointCloudPLY(positions: [SIMD3<Float>], colours: [SIMD3<UInt8>]) -> Data {
        let header = "ply\nformat binary_little_endian 1.0\nelement vertex \(positions.count)\n"
            + "property float x\nproperty float y\nproperty float z\n"
            + "property uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n"
        var data = Data(header.utf8)
        data.reserveCapacity(data.count + positions.count * 15)
        for i in 0..<positions.count {
            append(positions[i].x, to: &data)
            append(positions[i].y, to: &data)
            append(positions[i].z, to: &data)
            data.append(contentsOf: [colours[i].x, colours[i].y, colours[i].z])
        }
        return data
    }

    private static func number(_ value: Float) -> String {
        String(format: "%.5f", value)
    }

    private static func objText(_ mesh: ScanMesh, materialFile: String) -> String {
        var lines: [String] = []
        lines.reserveCapacity(mesh.vertexCount * 2 + mesh.triangleCount + 4)
        lines.append("mtllib \(materialFile)")
        lines.append("o scan")
        for i in 0..<mesh.vertexCount {
            let p = mesh.positions[i]
            let c = mesh.colours[i]
            lines.append("v \(number(p.x)) \(number(p.y)) \(number(p.z)) \(number(Float(c.x) / 255)) \(number(Float(c.y) / 255)) \(number(Float(c.z) / 255))")
        }
        for i in 0..<mesh.vertexCount {
            let n = mesh.normals[i]
            lines.append("vn \(number(n.x)) \(number(n.y)) \(number(n.z))")
        }
        lines.append("usemtl scan")
        var t = 0
        while t + 2 < mesh.indices.count {
            let a = mesh.indices[t] + 1
            let b = mesh.indices[t + 1] + 1
            let c = mesh.indices[t + 2] + 1
            lines.append("f \(a)//\(a) \(b)//\(b) \(c)//\(c)")
            t += 3
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func usdz(_ mesh: ScanMesh, base: String, folder: URL) throws -> URL {
        let triangleCount = mesh.triangleCount
        let columns = max(1, Int(ceil(sqrt(Double(triangleCount)))))
        let side = columns * 2
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        var vertexData = Data()
        vertexData.reserveCapacity(triangleCount * 3 * 32)
        var indexData = Data()
        indexData.reserveCapacity(triangleCount * 3 * 4)

        func setTexel(_ x: Int, _ y: Int, _ colour: SIMD3<Float>) {
            let offset = (y * side + x) * 4
            pixels[offset] = UInt8(max(0, min(255, colour.x)))
            pixels[offset + 1] = UInt8(max(0, min(255, colour.y)))
            pixels[offset + 2] = UInt8(max(0, min(255, colour.z)))
        }
        func uv(_ x: Int, _ y: Int) -> SIMD2<Float> {
            SIMD2((Float(x) + 0.5) / Float(side), 1 - (Float(y) + 0.5) / Float(side))
        }

        for t in 0..<triangleCount {
            let ids = [Int(mesh.indices[t * 3]), Int(mesh.indices[t * 3 + 1]), Int(mesh.indices[t * 3 + 2])]
            let cx = (t % columns) * 2
            let cy = (t / columns) * 2
            let colours = ids.map { SIMD3(Float(mesh.colours[$0].x), Float(mesh.colours[$0].y), Float(mesh.colours[$0].z)) }
            setTexel(cx, cy, colours[0])
            setTexel(cx + 1, cy, colours[1])
            setTexel(cx, cy + 1, colours[2])
            setTexel(cx + 1, cy + 1, (colours[0] + colours[1] + colours[2]) / 3)
            let coordinates = [uv(cx, cy), uv(cx + 1, cy), uv(cx, cy + 1)]
            for k in 0..<3 {
                let p = mesh.positions[ids[k]]
                let n = mesh.normals[ids[k]]
                let floats: [Float] = [p.x, p.y, p.z, n.x, n.y, n.z, coordinates[k].x, coordinates[k].y]
                floats.withUnsafeBytes { vertexData.append(contentsOf: $0) }
                append(UInt32(t * 3 + k), to: &indexData)
            }
        }

        let textureURL = folder.appendingPathComponent(base + "-colour.png")
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let png = UIImage(cgImage: image).pngData() else { throw ScanExportError.failed }
        try png.write(to: textureURL)

        let descriptor = MDLVertexDescriptor()
        descriptor.attributes[0] = MDLVertexAttribute(name: MDLVertexAttributePosition, format: .float3, offset: 0, bufferIndex: 0)
        descriptor.attributes[1] = MDLVertexAttribute(name: MDLVertexAttributeNormal, format: .float3, offset: 12, bufferIndex: 0)
        descriptor.attributes[2] = MDLVertexAttribute(name: MDLVertexAttributeTextureCoordinate, format: .float2, offset: 24, bufferIndex: 0)
        descriptor.layouts[0] = MDLVertexBufferLayout(stride: 32)

        let material = MDLMaterial(name: "scan", scatteringFunction: MDLPhysicallyPlausibleScatteringFunction())
        material.setProperty(MDLMaterialProperty(name: "baseColor", semantic: .baseColor, url: textureURL))
        let submesh = MDLSubmesh(indexBuffer: MDLMeshBufferData(type: .index, data: indexData),
                                 indexCount: triangleCount * 3, indexType: .uInt32, geometryType: .triangles, material: material)
        let modelMesh = MDLMesh(vertexBuffer: MDLMeshBufferData(type: .vertex, data: vertexData),
                                vertexCount: triangleCount * 3, descriptor: descriptor, submeshes: [submesh])
        modelMesh.name = base
        let asset = MDLAsset()
        asset.add(modelMesh)
        let url = folder.appendingPathComponent(base + ".usdz")
        try asset.export(to: url)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ScanExportError.failed }
        return url
    }
}
