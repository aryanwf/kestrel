import ARKit
import simd
import UIKit

struct ARPose {
    let time: Double
    let cameraToWorld: simd_float4x4
    let worldToCamera: simd_float4x4
    let focal: SIMD2<Float>
    let principal: SIMD2<Float>
    let imageSize: SIMD2<Float>
    let imageToView: CGAffineTransform
    let viewToImage: CGAffineTransform
    let uprightSize: CGSize
    let uprightScale: Float

    init(frame: ARFrame, orientation: UIInterfaceOrientation) {
        let camera = frame.camera
        let resolution = camera.imageResolution
        let upright = ARFrameConverter.outputSize(sensor: resolution, orientation: orientation)
        let toView = frame.displayTransform(for: orientation, viewportSize: upright)
        let intrinsics = camera.intrinsics
        let across = orientation.isLandscape ? resolution.width : resolution.height
        time = frame.timestamp
        cameraToWorld = camera.transform
        worldToCamera = camera.transform.inverse
        focal = SIMD2(intrinsics[0][0], intrinsics[1][1])
        principal = SIMD2(intrinsics[2][0], intrinsics[2][1])
        imageSize = SIMD2(Float(resolution.width), Float(resolution.height))
        imageToView = toView
        viewToImage = toView.inverted()
        uprightSize = upright
        uprightScale = Float(upright.width / across)
    }

    var position: SIMD3<Float> {
        SIMD3(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z)
    }

    var uprightFocal: Float { focal.x * uprightScale }

    func depth(of world: SIMD3<Float>) -> Float {
        -(worldToCamera * SIMD4(world, 1)).z
    }

    func project(_ world: SIMD3<Float>) -> (point: CGPoint, depth: Float)? {
        let local = worldToCamera * SIMD4(world, 1)
        let depth = -local.z
        guard depth > 0.05 else { return nil }
        let u = focal.x * local.x / depth + principal.x
        let v = principal.y - focal.y * local.y / depth
        let point = CGPoint(x: CGFloat(u / imageSize.x), y: CGFloat(v / imageSize.y)).applying(imageToView)
        return (point, depth)
    }

    func point(through view: CGPoint, depth: Float) -> SIMD3<Float> {
        let image = view.applying(viewToImage)
        let u = Float(image.x) * imageSize.x
        let v = Float(image.y) * imageSize.y
        let local = SIMD4<Float>((u - principal.x) / focal.x * depth, -(v - principal.y) / focal.y * depth, -depth, 1)
        let world = cameraToWorld * local
        return SIMD3(world.x, world.y, world.z)
    }

    func ray(through view: CGPoint) -> (origin: SIMD3<Float>, direction: SIMD3<Float>) {
        (position, simd_normalize(point(through: view, depth: 1) - position))
    }
}
