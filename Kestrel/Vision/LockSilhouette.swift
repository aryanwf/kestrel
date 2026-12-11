import Foundation
import CoreGraphics
import CoreImage
import CoreVideo
import Vision
import QuartzCore

struct SilhouetteOutline {
    let lockID: Int
    let time: Double

    let segments: [CGPoint]
}

final class LockSilhouetteGenerator {

    private static let maxDimension: CGFloat = 256
    private static let minArea: CGFloat = 0.002
    private static let cellsAcross = 72
    private static let minimumInterval = 0.12
    private static let busyBudgetMs = 8.0

    private let queue = DispatchQueue(label: "kestrel.lock.silhouette", qos: .utility)
    private let guardLock = NSLock()
    private var busy = false
    private var lastStart = 0.0
    private var averageCost = 0.05
    private var enabledRead = -10.0
    private var enabled = true

    func submit(buffer: CVPixelBuffer, rect: CGRect, lockID: Int, trackMs: Double, completion: @escaping (SilhouetteOutline) -> Void) {
        let now = CACurrentMediaTime()
        guardLock.lock()
        if now - enabledRead > 0.5 {
            enabledRead = now
            enabled = HUDOptions.read().silhouette
        }
        let interval = max(Self.minimumInterval, averageCost * 4)
        let allowed = enabled && !busy && now - lastStart >= interval
            && rect.width * rect.height >= Self.minArea && !Self.underPressure(trackMs: trackMs)
        if allowed {
            busy = true
            lastStart = now
        }
        guardLock.unlock()
        guard allowed else { return }

        queue.async { [self] in
            let started = CACurrentMediaTime()
            let outline = Self.generate(buffer: buffer, rect: rect, lockID: lockID)
            let cost = CACurrentMediaTime() - started
            guardLock.lock()
            busy = false
            averageCost = averageCost * 0.7 + cost * 0.3
            guardLock.unlock()
            if let outline { completion(outline) }
        }
    }

    private static func underPressure(trackMs: Double) -> Bool {
        let info = ProcessInfo.processInfo
        if info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue || info.isLowPowerModeEnabled { return true }
        return trackMs > busyBudgetMs
    }

    private static func generate(buffer: CVPixelBuffer, rect: CGRect, lockID: Int) -> SilhouetteOutline? {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let region = rect.insetBy(dx: -rect.width * 0.08, dy: -rect.height * 0.08).intersection(unit)
        guard !region.isNull, let image = makeImage(buffer, region: region) else { return nil }

        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let result = request.results?.first, !result.allInstances.isEmpty else { return nil }

        let instances = centralInstance(result)
        guard let mask = try? result.generateScaledMaskForImage(forInstances: instances, from: handler) else { return nil }
        guard let segments = contour(mask, region: region, source: rect), segments.count >= 8 else { return nil }
        return SilhouetteOutline(lockID: lockID, time: CACurrentMediaTime(), segments: segments)
    }

    private static func makeImage(_ buffer: CVPixelBuffer, region: CGRect) -> CGImage? {
        let width = CGFloat(CVPixelBufferGetWidth(buffer))
        let height = CGFloat(CVPixelBufferGetHeight(buffer))
        let crop = CGRect(x: region.minX * width, y: (1 - region.maxY) * height,
                          width: region.width * width, height: region.height * height).integral
        guard crop.width >= 16, crop.height >= 16 else { return nil }
        var image = CIImage(cvPixelBuffer: buffer)
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let scale = min(1, maxDimension / max(crop.width, crop.height))
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let output = CGRect(x: 0, y: 0, width: max(1, floor(crop.width * scale)), height: max(1, floor(crop.height * scale)))
        return Imaging.context.createCGImage(image, from: output)
    }

    private static func centralInstance(_ result: VNInstanceMaskObservation) -> IndexSet {
        let labels = result.instanceMask
        CVPixelBufferLockBaseAddress(labels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(labels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(labels) else { return result.allInstances }

        let width = CVPixelBufferGetWidth(labels)
        let height = CVPixelBufferGetHeight(labels)
        let stride = CVPixelBufferGetBytesPerRow(labels)
        let step = max(1, min(width, height) / 64)
        var counts = [Int](repeating: 0, count: 256)
        var y = height / 4
        while y < height * 3 / 4 {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            var x = width / 4
            while x < width * 3 / 4 {
                counts[Int(row[x])] += 1
                x += step
            }
            y += step
        }
        var best = 0
        var bestCount = 0
        for index in 1..<256 where counts[index] > bestCount {
            best = index
            bestCount = counts[index]
        }
        return bestCount > 0 ? IndexSet(integer: best) : result.allInstances
    }

    private static func contour(_ mask: CVPixelBuffer, region: CGRect, source: CGRect) -> [CGPoint]? {
        guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent32Float else { return nil }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }

        let width = CVPixelBufferGetWidth(mask)
        let height = CVPixelBufferGetHeight(mask)
        let stride = CVPixelBufferGetBytesPerRow(mask)
        let cell = max(1, max(width, height) / cellsAcross)
        let gridWidth = width / cell + 2
        let gridHeight = height / cell + 2

        var field = [Float](repeating: 0, count: gridWidth * gridHeight)
        var inside = 0
        for gy in 1..<(gridHeight - 1) {
            let py = (gy - 1) * cell + cell / 2
            guard py < height else { continue }
            let row = base.advanced(by: py * stride).assumingMemoryBound(to: Float.self)
            for gx in 1..<(gridWidth - 1) {
                let px = (gx - 1) * cell + cell / 2
                guard px < width else { continue }
                let value = row[px]
                field[gy * gridWidth + gx] = value
                if value >= 0.5 { inside += 1 }
            }
        }
        let coverage = Double(inside) / Double(gridWidth * gridHeight)
        guard coverage > 0.04, coverage < 0.95 else { return nil }

        let toRelative: (Double, Double) -> CGPoint = { gx, gy in
            let u = ((gx - 1) * Double(cell) + Double(cell) / 2 + 0.5) / Double(width)
            let v = ((gy - 1) * Double(cell) + Double(cell) / 2 + 0.5) / Double(height)
            let frameX = Double(region.minX) + u * Double(region.width)
            let frameY = Double(region.minY) + v * Double(region.height)
            return CGPoint(x: (frameX - Double(source.minX)) / Double(source.width),
                           y: (frameY - Double(source.minY)) / Double(source.height))
        }

        enum Edge { case top, right, bottom, left }
        let table: [[(Edge, Edge)]] = [
            [], [(.left, .top)], [(.top, .right)], [(.left, .right)],
            [(.right, .bottom)], [(.left, .top), (.right, .bottom)], [(.top, .bottom)], [(.left, .bottom)],
            [(.left, .bottom)], [(.top, .bottom)], [(.left, .top), (.right, .bottom)], [(.right, .bottom)],
            [(.left, .right)], [(.top, .right)], [(.left, .top)], [],
        ]

        var segments: [CGPoint] = []
        segments.reserveCapacity(1024)
        for cy in 0..<(gridHeight - 1) {
            for cx in 0..<(gridWidth - 1) {
                let a = field[cy * gridWidth + cx]
                let b = field[cy * gridWidth + cx + 1]
                let c = field[(cy + 1) * gridWidth + cx + 1]
                let d = field[(cy + 1) * gridWidth + cx]
                var index = 0
                if a >= 0.5 { index |= 1 }
                if b >= 0.5 { index |= 2 }
                if c >= 0.5 { index |= 4 }
                if d >= 0.5 { index |= 8 }
                guard index != 0, index != 15 else { continue }

                func crossing(_ from: Float, _ to: Float) -> Double {
                    let span = to - from
                    return abs(span) < 1e-6 ? 0.5 : Double(min(max((0.5 - from) / span, 0), 1))
                }
                func point(_ edge: Edge) -> CGPoint {
                    let x = Double(cx), y = Double(cy)
                    switch edge {
                    case .top: return toRelative(x + crossing(a, b), y)
                    case .right: return toRelative(x + 1, y + crossing(b, c))
                    case .bottom: return toRelative(x + crossing(d, c), y + 1)
                    case .left: return toRelative(x, y + crossing(a, d))
                    }
                }
                for (from, to) in table[index] {
                    segments.append(point(from))
                    segments.append(point(to))
                }
            }
        }
        return segments
    }
}
