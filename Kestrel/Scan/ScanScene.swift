import Metal
import SceneKit
import UIKit
import simd

enum ScanShading: String, CaseIterable, Identifiable {
    case textured
    case colour
    case clay
    case wireframe
    case dots

    var id: String { rawValue }

    var title: String {
        switch self {
        case .textured: return "Textured"
        case .colour: return "Colour"
        case .clay: return "Clay"
        case .wireframe: return "Wireframe"
        case .dots: return "Dots"
        }
    }
}

final class ScanSceneBundle {
    let scene = SCNScene()
    let camera = SCNNode()
    let centre: SCNVector3
    private let nodes: [ScanShading: SCNNode]

    var hasTexture: Bool { nodes[.textured] != nil }

    var shadings: [ScanShading] { ScanShading.allCases.filter { nodes[$0] != nil } }

    private static func texturedNode(_ model: ScanTexturedModel) -> SCNNode? {
        guard let image = UIImage(data: model.jpeg) else { return nil }
        let mesh = model.mesh
        let count = mesh.vertexCount
        var positionData = Data(count: count * 12)
        var normalData = Data(count: count * 12)
        var uvData = Data(count: count * 8)
        positionData.withUnsafeMutableBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for i in 0..<count {
                floats[i * 3] = mesh.positions[i].x
                floats[i * 3 + 1] = mesh.positions[i].y
                floats[i * 3 + 2] = mesh.positions[i].z
            }
        }
        normalData.withUnsafeMutableBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for i in 0..<count {
                floats[i * 3] = mesh.normals[i].x
                floats[i * 3 + 1] = mesh.normals[i].y
                floats[i * 3 + 2] = mesh.normals[i].z
            }
        }
        uvData.withUnsafeMutableBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for i in 0..<count {
                floats[i * 2] = mesh.uvs[i].x
                floats[i * 2 + 1] = mesh.uvs[i].y
            }
        }
        let sources = [
            SCNGeometrySource(data: positionData, semantic: .vertex, vectorCount: count, usesFloatComponents: true,
                              componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12),
            SCNGeometrySource(data: normalData, semantic: .normal, vectorCount: count, usesFloatComponents: true,
                              componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12),
            SCNGeometrySource(data: uvData, semantic: .texcoord, vectorCount: count, usesFloatComponents: true,
                              componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: 8)
        ]
        let element = SCNGeometryElement(data: mesh.indices.withUnsafeBytes { Data($0) }, primitiveType: .triangles,
                                         primitiveCount: mesh.triangleCount, bytesPerIndex: 4)
        let geometry = SCNGeometry(sources: sources, elements: [element])
        let material = SCNMaterial()
        material.isDoubleSided = true
        material.lightingModel = .constant
        material.diffuse.contents = image
        material.diffuse.minificationFilter = .linear
        material.diffuse.magnificationFilter = .linear
        material.diffuse.mipFilter = .linear
        material.diffuse.maxAnisotropy = 8
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    init(mesh: ScanMesh, texture: ScanTexturedModel? = nil) {
        let count = mesh.vertexCount
        var positionData = Data(count: count * 12)
        var normalData = Data(count: count * 12)
        var colourData = Data(count: count * 16)
        positionData.withUnsafeMutableBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for i in 0..<count {
                floats[i * 3] = mesh.positions[i].x
                floats[i * 3 + 1] = mesh.positions[i].y
                floats[i * 3 + 2] = mesh.positions[i].z
            }
        }
        normalData.withUnsafeMutableBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for i in 0..<count {
                floats[i * 3] = mesh.normals[i].x
                floats[i * 3 + 1] = mesh.normals[i].y
                floats[i * 3 + 2] = mesh.normals[i].z
            }
        }
        colourData.withUnsafeMutableBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for i in 0..<count {
                floats[i * 4] = Float(mesh.colours[i].x) / 255
                floats[i * 4 + 1] = Float(mesh.colours[i].y) / 255
                floats[i * 4 + 2] = Float(mesh.colours[i].z) / 255
                floats[i * 4 + 3] = 1
            }
        }
        let vertexSource = SCNGeometrySource(data: positionData, semantic: .vertex, vectorCount: count, usesFloatComponents: true,
                                             componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let normalSource = SCNGeometrySource(data: normalData, semantic: .normal, vectorCount: count, usesFloatComponents: true,
                                             componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let colourSource = SCNGeometrySource(data: colourData, semantic: .color, vectorCount: count, usesFloatComponents: true,
                                             componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
        let indexData = mesh.indices.withUnsafeBytes { Data($0) }
        func triangles() -> SCNGeometryElement {
            SCNGeometryElement(data: indexData, primitiveType: .triangles, primitiveCount: mesh.triangleCount, bytesPerIndex: 4)
        }
        var pointIndices = Data(count: count * 4)
        pointIndices.withUnsafeMutableBytes { raw in
            let values = raw.bindMemory(to: UInt32.self)
            for i in 0..<count { values[i] = UInt32(i) }
        }
        let pointElement = SCNGeometryElement(data: pointIndices, primitiveType: .point, primitiveCount: count, bytesPerIndex: 4)
        pointElement.pointSize = 2.5
        pointElement.minimumPointScreenSpaceRadius = 1.2
        pointElement.maximumPointScreenSpaceRadius = 4

        func material(_ configure: (SCNMaterial) -> Void) -> SCNMaterial {
            let result = SCNMaterial()
            result.isDoubleSided = true
            configure(result)
            return result
        }

        let colourGeometry = SCNGeometry(sources: [vertexSource, normalSource, colourSource], elements: [triangles()])
        colourGeometry.materials = [material { $0.diffuse.contents = UIColor.white; $0.lightingModel = .blinn; $0.specular.contents = UIColor(white: 0.12, alpha: 1) }]

        let clayGeometry = SCNGeometry(sources: [vertexSource, normalSource], elements: [triangles()])
        clayGeometry.materials = [material { $0.diffuse.contents = UIColor(white: 0.82, alpha: 1); $0.lightingModel = .blinn; $0.specular.contents = UIColor(white: 0.2, alpha: 1) }]

        let wireGeometry = SCNGeometry(sources: [vertexSource, normalSource, colourSource], elements: [triangles()])
        wireGeometry.materials = [material { $0.diffuse.contents = UIColor.white; $0.fillMode = .lines; $0.lightingModel = .constant }]

        let dotGeometry = SCNGeometry(sources: [vertexSource, normalSource, colourSource], elements: [pointElement])
        dotGeometry.materials = [material { $0.diffuse.contents = UIColor.white; $0.lightingModel = .constant }]

        let colourNode = SCNNode(geometry: colourGeometry)
        let clayNode = SCNNode(geometry: clayGeometry)
        let wireNode = SCNNode(geometry: wireGeometry)
        let dotNode = SCNNode(geometry: dotGeometry)
        var shadingNodes: [ScanShading: SCNNode] = [.colour: colourNode, .clay: clayNode, .wireframe: wireNode, .dots: dotNode]
        if let texture, let texturedNode = Self.texturedNode(texture) { shadingNodes[.textured] = texturedNode }
        nodes = shadingNodes
        let box = mesh.bounds
        let middle = (box.low + box.high) / 2
        let extent = max(simd_length(box.high - box.low), 0.05)
        centre = SCNVector3(middle.x, middle.y, middle.z)

        let model = SCNNode()
        for node in nodes.values { model.addChildNode(node) }
        scene.rootNode.addChildNode(model)
        scene.background.contents = UIColor(red: 0.03, green: 0.04, blue: 0.06, alpha: 1)

        let cameraObject = SCNCamera()
        cameraObject.zNear = 0.01
        cameraObject.zFar = Double(extent) * 20
        cameraObject.fieldOfView = 40
        camera.camera = cameraObject
        camera.position = SCNVector3(middle.x, middle.y, middle.z + extent * 1.5)
        scene.rootNode.addChildNode(camera)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 450
        ambient.light?.color = UIColor(white: 1, alpha: 1)
        scene.rootNode.addChildNode(ambient)

        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 900
        key.eulerAngles = SCNVector3(-0.5, 0.4, 0)
        camera.addChildNode(key)

        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light?.type = .directional
        fill.light?.intensity = 300
        fill.eulerAngles = SCNVector3(0.3, -0.9, 0)
        camera.addChildNode(fill)

        apply(nodes[.textured] != nil ? .textured : .colour)
    }

    func apply(_ shading: ScanShading) {
        for (key, node) in nodes { node.isHidden = key != shading }
    }

    func snapshot(size: CGSize) -> UIImage? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }
}
