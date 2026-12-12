import CoreImage
import CoreVideo
import UIKit

final class ARFrameConverter {
    private static let longSide: CGFloat = 1440

    private struct PoolKey: Hashable {
        let width: Int
        let height: Int
    }

    private var pools: [PoolKey: CVPixelBufferPool] = [:]
    private let colourSpace = CGColorSpaceCreateDeviceRGB()

    static func outputSize(sensor: CGSize, orientation: UIInterfaceOrientation) -> CGSize {
        let long = max(sensor.width, sensor.height)
        let short = min(sensor.width, sensor.height)
        let scale = min(1, longSide / max(long, 1))
        let outLong = (long * scale / 2).rounded() * 2
        let outShort = (short * scale / 2).rounded() * 2
        return orientation.isLandscape ? CGSize(width: outLong, height: outShort) : CGSize(width: outShort, height: outLong)
    }

    func convert(_ source: CVPixelBuffer, orientation: UIInterfaceOrientation) -> CVPixelBuffer? {
        let sensor = CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source))
        let target = Self.outputSize(sensor: sensor, orientation: orientation)
        guard let output = makeBuffer(width: Int(target.width), height: Int(target.height)) else { return nil }

        var image = CIImage(cvPixelBuffer: source).oriented(orientation.imageOrientation)
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        image = image.transformed(by: CGAffineTransform(scaleX: target.width / image.extent.width,
                                                        y: target.height / image.extent.height))
        Imaging.context.render(image, to: output, bounds: CGRect(origin: .zero, size: target), colorSpace: colourSpace)
        return output
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let key = PoolKey(width: width, height: height)
        if pools[key] == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            pools[key] = pool
        }
        guard let pool = pools[key] else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
