import Foundation
import ModelIO
import UIKit
import simd

enum ScanExportFormat: String, CaseIterable, Identifiable {
    case usdz
    case obj
    case glb
    case ply

    var id: String { rawValue }

    var title: String {
        switch self {
        case .usdz: return "USDZ"
        case .obj: return "OBJ with MTL"
        case .glb: return "GLB"
        case .ply: return "PLY"
        }
    }
}

enum ScanExportError: Error {
    case failed
}

enum ScanExporter {
    static func export(_ mesh: ScanMesh, textured: ScanTexturedModel?, name: String, format: ScanExportFormat) throws -> [URL] {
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
            return try obj(mesh, textured: textured, base: base, folder: folder)
        case .glb:
            let url = folder.appendingPathComponent(base + ".glb")
            try glbData(mesh, textured: textured).write(to: url)
            return [url]
        case .usdz:
            if let textured { return [try texturedUSDZ(textured, base: base, folder: folder)] }
            return [try usdz(mesh, base: base, folder: folder)]
        }
    }

    private static func obj(_ mesh: ScanMesh, textured: ScanTexturedModel?, base: String, folder: URL) throws -> [URL] {
        let objURL = folder.appendingPathComponent(base + ".obj")
        let mtlURL = folder.appendingPathComponent(base + ".mtl")
        guard let textured else {
            try objText(mesh, materialFile: base + ".mtl", textured: false).write(to: objURL, atomically: true, encoding: .utf8)
            try "newmtl scan\nKd 1.0 1.0 1.0\nKa 0.0 0.0 0.0\nKs 0.0 0.0 0.0\nillum 1\n"
                .write(to: mtlURL, atomically: true, encoding: .utf8)
            return [objURL, mtlURL]
        }
        let textureURL = folder.appendingPathComponent(base + ".jpg")
        try objText(textured.mesh, materialFile: base + ".mtl", textured: true).write(to: objURL, atomically: true, encoding: .utf8)
        try "newmtl scan\nKd 1.0 1.0 1.0\nKa 0.0 0.0 0.0\nKs 0.0 0.0 0.0\nillum 1\nmap_Kd \(base).jpg\n"
            .write(to: mtlURL, atomically: true, encoding: .utf8)
        try textured.jpeg.write(to: textureURL)
        return [objURL, mtlURL, textureURL]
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

    private static func objText(_ mesh: ScanMesh, materialFile: String, textured: Bool) -> String {
        var lines: [String] = []
        lines.reserveCapacity(mesh.vertexCount * 3 + mesh.triangleCount + 4)
        lines.append("mtllib \(materialFile)")
        lines.append("o scan")
        for i in 0..<mesh.vertexCount {
            let p = mesh.positions[i]
            let c = mesh.colours[i]
            lines.append("v \(number(p.x)) \(number(p.y)) \(number(p.z)) \(number(Float(c.x) / 255)) \(number(Float(c.y) / 255)) \(number(Float(c.z) / 255))")
        }
        if textured {
            for i in 0..<mesh.vertexCount {
                lines.append("vt \(number(mesh.uvs[i].x)) \(number(1 - mesh.uvs[i].y))")
            }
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
            if textured {
                lines.append("f \(a)/\(a)/\(a) \(b)/\(b)/\(b) \(c)/\(c)/\(c)")
            } else {
                lines.append("f \(a)//\(a) \(b)//\(b) \(c)//\(c)")
            }
            t += 3
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func texturedUSDZ(_ textured: ScanTexturedModel, base: String, folder: URL) throws -> URL {
        let mesh = textured.mesh
        var vertexData = Data()
        vertexData.reserveCapacity(mesh.vertexCount * 32)
        for i in 0..<mesh.vertexCount {
            let p = mesh.positions[i]
            let n = mesh.normals[i]
            let floats: [Float] = [p.x, p.y, p.z, n.x, n.y, n.z, mesh.uvs[i].x, 1 - mesh.uvs[i].y]
            floats.withUnsafeBytes { vertexData.append(contentsOf: $0) }
        }
        let indexData = mesh.indices.withUnsafeBytes { Data($0) }
        let textureURL = folder.appendingPathComponent(base + "-colour.jpg")
        try textured.jpeg.write(to: textureURL)

        let descriptor = MDLVertexDescriptor()
        descriptor.attributes[0] = MDLVertexAttribute(name: MDLVertexAttributePosition, format: .float3, offset: 0, bufferIndex: 0)
        descriptor.attributes[1] = MDLVertexAttribute(name: MDLVertexAttributeNormal, format: .float3, offset: 12, bufferIndex: 0)
        descriptor.attributes[2] = MDLVertexAttribute(name: MDLVertexAttributeTextureCoordinate, format: .float2, offset: 24, bufferIndex: 0)
        descriptor.layouts[0] = MDLVertexBufferLayout(stride: 32)

        let material = MDLMaterial(name: "scan", scatteringFunction: MDLPhysicallyPlausibleScatteringFunction())
        material.setProperty(MDLMaterialProperty(name: "baseColor", semantic: .baseColor, url: textureURL))
        let submesh = MDLSubmesh(indexBuffer: MDLMeshBufferData(type: .index, data: indexData),
                                 indexCount: mesh.indices.count, indexType: .uInt32, geometryType: .triangles, material: material)
        let modelMesh = MDLMesh(vertexBuffer: MDLMeshBufferData(type: .vertex, data: vertexData),
                                vertexCount: mesh.vertexCount, descriptor: descriptor, submeshes: [submesh])
        modelMesh.name = base
        let asset = MDLAsset()
        asset.add(modelMesh)
        let url = folder.appendingPathComponent(base + ".usdz")
        try asset.export(to: url)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ScanExportError.failed }
        return url
    }

    static func glbData(_ mesh: ScanMesh, textured: ScanTexturedModel?) throws -> Data {
        let model = textured?.mesh ?? mesh
        let count = model.vertexCount
        var positions = Data()
        var normals = Data()
        var coordinates = Data()
        var colours = Data()
        var indices = Data()
        positions.reserveCapacity(count * 12)
        normals.reserveCapacity(count * 12)
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var high = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for i in 0..<count {
            let p = model.positions[i]
            let n = model.normals[i]
            low = simd_min(low, p)
            high = simd_max(high, p)
            [p.x, p.y, p.z].withUnsafeBytes { positions.append(contentsOf: $0) }
            [n.x, n.y, n.z].withUnsafeBytes { normals.append(contentsOf: $0) }
            if textured != nil {
                [model.uvs[i].x, model.uvs[i].y].withUnsafeBytes { coordinates.append(contentsOf: $0) }
            } else {
                colours.append(contentsOf: [model.colours[i].x, model.colours[i].y, model.colours[i].z, 255])
            }
        }
        model.indices.withUnsafeBytes { indices.append(contentsOf: $0) }

        var body = Data()
        var views: [[String: Any]] = []
        var accessors: [[String: Any]] = []
        var attributes: [String: Int] = [:]

        func addView(_ data: Data, target: Int?) -> Int {
            while body.count % 4 != 0 { body.append(0) }
            var view: [String: Any] = ["buffer": 0, "byteOffset": body.count, "byteLength": data.count]
            if let target { view["target"] = target }
            views.append(view)
            body.append(data)
            return views.count - 1
        }
        func addAccessor(view: Int, component: Int, count: Int, type: String, normalized: Bool = false, bounds: (SIMD3<Float>, SIMD3<Float>)? = nil) -> Int {
            var accessor: [String: Any] = ["bufferView": view, "componentType": component, "count": count, "type": type]
            if normalized { accessor["normalized"] = true }
            if let bounds {
                accessor["min"] = [bounds.0.x, bounds.0.y, bounds.0.z]
                accessor["max"] = [bounds.1.x, bounds.1.y, bounds.1.z]
            }
            accessors.append(accessor)
            return accessors.count - 1
        }

        attributes["POSITION"] = addAccessor(view: addView(positions, target: 34962), component: 5126, count: count, type: "VEC3", bounds: (low, high))
        attributes["NORMAL"] = addAccessor(view: addView(normals, target: 34962), component: 5126, count: count, type: "VEC3")
        if textured != nil {
            attributes["TEXCOORD_0"] = addAccessor(view: addView(coordinates, target: 34962), component: 5126, count: count, type: "VEC2")
        } else {
            attributes["COLOR_0"] = addAccessor(view: addView(colours, target: 34962), component: 5121, count: count, type: "VEC4", normalized: true)
        }
        let indexAccessor = addAccessor(view: addView(indices, target: 34963), component: 5125, count: model.indices.count, type: "SCALAR")

        var root: [String: Any] = [
            "asset": ["version": "2.0", "generator": "Kestrel"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0, "name": "scan"]]
        ]
        var material: [String: Any] = ["doubleSided": true]
        if let textured {
            let imageView = addView(textured.jpeg, target: nil)
            root["images"] = [["bufferView": imageView, "mimeType": "image/jpeg"]]
            root["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
            root["textures"] = [["sampler": 0, "source": 0]]
            material["pbrMetallicRoughness"] = ["baseColorTexture": ["index": 0], "metallicFactor": 0, "roughnessFactor": 1]
        } else {
            material["pbrMetallicRoughness"] = ["baseColorFactor": [1, 1, 1, 1], "metallicFactor": 0, "roughnessFactor": 1]
        }
        while body.count % 4 != 0 { body.append(0) }
        root["materials"] = [material]
        root["meshes"] = [["primitives": [["attributes": attributes, "indices": indexAccessor, "material": 0, "mode": 4]]]]
        root["accessors"] = accessors
        root["bufferViews"] = views
        root["buffers"] = [["byteLength": body.count]]

        var json = try JSONSerialization.data(withJSONObject: root)
        while json.count % 4 != 0 { json.append(0x20) }
        var data = Data()
        append(UInt32(0x4654_6C67), to: &data)
        append(UInt32(2), to: &data)
        append(UInt32(12 + 8 + json.count + 8 + body.count), to: &data)
        append(UInt32(json.count), to: &data)
        append(UInt32(0x4E4F_534A), to: &data)
        data.append(json)
        append(UInt32(body.count), to: &data)
        append(UInt32(0x004E_4942), to: &data)
        data.append(body)
        return data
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
