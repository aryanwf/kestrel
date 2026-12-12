import Metal
import MetalKit

final class ScanPreview {
    private let pipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState

    init?(device: MTLDevice, colourFormat: MTLPixelFormat) {
        guard let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "scanDotVertex"),
              let fragment = library.makeFunction(name: "scanDotFragment") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.depthAttachmentPixelFormat = .depth32Float
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = colourFormat
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .less
        depth.isDepthWriteEnabled = true
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor),
              let depthState = device.makeDepthStencilState(descriptor: depth) else { return nil }
        self.pipeline = pipeline
        self.depthState = depthState
    }

    func draw(_ encoder: MTLRenderCommandEncoder, fusion: ScanFusion, size: CGSize, focal: Float, scale: Float,
              yaw: Float, pitch: Float, mirrored: Bool, tint: SIMD4<Float>,
              palette: (stops: [SIMD4<Float>], range: SIMD2<Float>)? = nil, pivot: Float? = nil) {
        guard let vertices = fusion.previewVertices, let normals = fusion.previewNormals,
              let colours = fusion.previewColours, fusion.lastIntrinsics.x > 0 else { return }
        let spacing = 2 / fusion.lastIntrinsics.x * focal * Float(size.height) / 2
        let points = max(1.6, spacing / max(scale, 1) * 1.2)
        var uniforms = ScanDrawParams(
            view: SIMD4(Float(size.width), Float(size.height), focal, scale),
            trig: SIMD4(cos(yaw), sin(yaw), cos(pitch), sin(pitch)),
            pivot: SIMD4(pivot ?? fusion.volumeCentre.z, 0, 0, 0),
            look: SIMD4(mirrored ? 1 : 0, palette == nil ? 0.55 : 0, points, 0),
            tint: SIMD4(tint.x, tint.y, tint.z, palette == nil ? 0 : 1),
            range: SIMD4(palette?.range.x ?? 0, palette?.range.y ?? 1, 0, 0),
            palette0: palette?.stops[0] ?? .zero, palette1: palette?.stops[1] ?? .zero,
            palette2: palette?.stops[2] ?? .zero, palette3: palette?.stops[3] ?? .zero)
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depthState)
        encoder.setVertexTexture(vertices, index: 0)
        encoder.setVertexTexture(normals, index: 1)
        encoder.setVertexTexture(colours, index: 2)
        encoder.setVertexBuffer(fusion.poseBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ScanDrawParams>.stride, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: vertices.width * vertices.height)
    }
}
