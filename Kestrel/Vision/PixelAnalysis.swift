import Foundation
import CoreVideo
import CoreGraphics

/// Read-only view of a locked BGRA pixel buffer.
struct PixelView {
    let base: UnsafePointer<UInt8>
    let bytesPerRow: Int
    let width: Int
    let height: Int

    @inline(__always) func rgb(_ x: Int, _ y: Int) -> (r: Float, g: Float, b: Float) {
        let p = base + y * bytesPerRow + x * 4
        return (Float(p[2]) * (1.0 / 255.0), Float(p[1]) * (1.0 / 255.0), Float(p[0]) * (1.0 / 255.0))
    }

    @inline(__always) func green(_ x: Int, _ y: Int) -> Int {
        Int((base + y * bytesPerRow + x * 4)[1])
    }
}

/// Cheap CPU analysis on sparse pixel grids. All functions expect normalized top-left rects.
enum PixelAnalysis {
    /// Locks the buffer for reading and runs `body`. Returns nil when the buffer is not 32-bit BGRA.
    static func withPixels<T>(_ buffer: CVPixelBuffer, _ body: (PixelView) -> T) -> T? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let view = PixelView(
            base: UnsafePointer(base.assumingMemoryBound(to: UInt8.self)),
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer)
        )
        return body(view)
    }

    /// Pixel-space sub-rectangle of a normalized rect, clamped to the frame. Nil when too small.
    private static func region(_ view: PixelView, rect: CGRect, fx: ClosedRange<CGFloat>, fy: ClosedRange<CGFloat>) -> (x0: Int, y0: Int, x1: Int, y1: Int)? {
        let w = CGFloat(view.width)
        let h = CGFloat(view.height)
        let x0 = max(0, Int((rect.minX + rect.width * fx.lowerBound) * w))
        let x1 = min(view.width - 1, Int((rect.minX + rect.width * fx.upperBound) * w))
        let y0 = max(0, Int((rect.minY + rect.height * fy.lowerBound) * h))
        let y1 = min(view.height - 1, Int((rect.minY + rect.height * fy.upperBound) * h))
        guard x1 - x0 >= 4, y1 - y0 >= 4 else { return nil }
        return (x0, y0, x1, y1)
    }

    @inline(__always) static func hsv(_ r: Float, _ g: Float, _ b: Float) -> (h: Float, s: Float, v: Float) {
        let mx = max(r, max(g, b))
        let mn = min(r, min(g, b))
        let d = mx - mn
        var h: Float = 0
        if d > 0 {
            if mx == r {
                h = 60 * ((g - b) / d).truncatingRemainder(dividingBy: 6)
            } else if mx == g {
                h = 60 * ((b - r) / d + 2)
            } else {
                h = 60 * ((r - g) / d + 4)
            }
            if h < 0 { h += 360 }
        }
        return (h, mx > 0 ? d / mx : 0, mx)
    }

    // MARK: Vehicle colour

    static func colourIndex(h: Float, s: Float, v: Float) -> VehicleColour {
        if v < 0.18 { return .black }
        if s < 0.14 {
            if v > 0.82 { return .white }
            if v > 0.52 { return .silver }
            return .gray
        }
        if h < 12 || h >= 300 {
            if v < 0.4 && s > 0.3 { return .brown }
            return .red
        }
        if h < 40 {
            if s < 0.38 && v > 0.55 { return .beige }
            if v < 0.55 { return .brown }
            return .orange
        }
        if h < 70 {
            if s < 0.35 && v > 0.55 { return .beige }
            if v < 0.5 { return .brown }
            return .yellow
        }
        if h < 170 { return .green }
        return .blue
    }

    /// One frame's colour vote for a vehicle: majority over a sparse grid on the lower-middle body.
    static func vehicleColour(_ view: PixelView, rect: CGRect) -> VehicleColour? {
        guard let r = region(view, rect: rect, fx: 0.2...0.8, fy: 0.45...0.85) else { return nil }
        let nx = 8
        let ny = 6
        var counts = [Int](repeating: 0, count: VehicleColour.allCases.count)
        for j in 0..<ny {
            let y = r.y0 + (r.y1 - r.y0) * j / max(1, ny - 1)
            for i in 0..<nx {
                let x = r.x0 + (r.x1 - r.x0) * i / max(1, nx - 1)
                let c = view.rgb(x, y)
                let q = hsv(c.r, c.g, c.b)
                let colour = colourIndex(h: q.h, s: q.s, v: q.v)
                if let idx = VehicleColour.allCases.firstIndex(of: colour) { counts[idx] += 1 }
            }
        }
        guard let best = counts.indices.max(by: { counts[$0] < counts[$1] }), counts[best] > 0 else { return nil }
        return VehicleColour.allCases[best]
    }

    // MARK: Traffic light

    /// Bright saturated pixels vote for red / amber / green. Unknown when too few lit pixels are found.
    static func signalState(_ view: PixelView, rect: CGRect) -> SignalState {
        guard let r = region(view, rect: rect, fx: 0.1...0.9, fy: 0.0...1.0) else { return .unknown }
        let nx = 12
        let ny = 24
        var red = 0
        var amber = 0
        var green = 0
        for j in 0..<ny {
            let y = r.y0 + (r.y1 - r.y0) * j / (ny - 1)
            for i in 0..<nx {
                let x = r.x0 + (r.x1 - r.x0) * i / (nx - 1)
                let c = view.rgb(x, y)
                let q = hsv(c.r, c.g, c.b)
                guard q.v > 0.72, q.s > 0.45 else { continue }
                if q.h < 18 || q.h >= 335 {
                    red += 1
                } else if q.h >= 18 && q.h < 65 {
                    amber += 1
                } else if q.h >= 80 && q.h < 195 {
                    green += 1
                }
            }
        }
        let best = max(red, max(amber, green))
        guard best >= 2 else { return .unknown }
        if red == best { return .red }
        if amber == best { return .amber }
        return .green
    }

    // MARK: Sharpness

    /// Mean absolute green-channel gradient over a sparse grid. Higher is sharper (a proxy, not Laplacian variance).
    static func sharpness(_ view: PixelView, rect: CGRect) -> Float {
        guard let r = region(view, rect: rect, fx: 0.05...0.95, fy: 0.05...0.95) else { return 0 }
        let nx = 24
        let ny = 16
        let step = 3
        var sum = 0
        var n = 0
        for j in 0..<ny {
            let y = min(view.height - 1 - step, r.y0 + (r.y1 - r.y0) * j / (ny - 1))
            for i in 0..<nx {
                let x = min(view.width - 1 - step, r.x0 + (r.x1 - r.x0) * i / (nx - 1))
                let g = view.green(x, y)
                sum += abs(view.green(x + step, y) - g) + abs(view.green(x, y + step) - g)
                n += 1
            }
        }
        return n > 0 ? Float(sum) / Float(n) / 255.0 : 0
    }
}

// MARK: - Range and closing speed

enum Ranging {
    /// Plate width in metres. US 0.305, EU 0.52.
    static let plateWidthMetres = 0.305

    private enum Dimension { case width, height }

    private static func realSize(_ track: Track) -> (Dimension, Double)? {
        switch track.category {
        case .veh:
            switch track.label {
            case "TRUCK": return (.width, 2.5)
            case "BUS", "TRAIN": return (.width, 2.55)
            case "MOTO": return (.height, 1.4)
            default: return (.width, 1.8)
            }
        case .ped: return (.height, 1.7)
        case .cyc: return (.height, 1.7)
        case .sig: return (.height, 1.0)
        case .sgn:
            switch track.label {
            case "STOP SIGN": return (.width, 0.75)
            case "HYDRANT": return (.height, 0.75)
            default: return (.height, 1.2)
            }
        case .anm, .obj: return nil
        }
    }

    /// Focal length in pixels. The sensor's horizontal FOV spans the long side of the 16:9 frame in both orientations.
    static func focalPixels(fovDegrees: Double, frameSize: CGSize) -> Double? {
        guard fovDegrees > 5, fovDegrees < 170 else { return nil }
        let longSide = Double(max(frameSize.width, frameSize.height))
        guard longSide > 0 else { return nil }
        return (longSide / 2) / tan(fovDegrees * .pi / 360)
    }

    /// Range in metres from the plate width if known, else from the class's real-world size. Nil when clipped or implausible.
    static func range(for track: Track, focal: Double, frameSize: CGSize) -> Double? {
        if track.category == .veh, let plate = track.plates.max(by: { $0.confidence < $1.confidence }) {
            let wPx = Double(plate.relRect.width * track.rect.width * frameSize.width)
            if wPx >= 6 {
                return clamp(focal * plateWidthMetres / wPx)
            }
        }
        guard let (dim, metres) = realSize(track) else { return nil }
        let r = track.rect
        let edge: CGFloat = 0.006
        switch dim {
        case .width:
            if r.minX < edge || r.maxX > 1 - edge { return nil }
            let px = Double(r.width * frameSize.width)
            return px >= 8 ? clamp(focal * metres / px) : nil
        case .height:
            if r.minY < edge || r.maxY > 1 - edge { return nil }
            let px = Double(r.height * frameSize.height)
            return px >= 8 ? clamp(focal * metres / px) : nil
        }
    }

    /// True when the last samples (about 0.5 s) lie close to a straight line: at least 4 samples over 0.25 s and the
    /// residual under 4 % of the range.
    private static func isSteady(_ h: [(t: Double, r: Double)]) -> Bool {
        guard h.count >= 4, let first = h.first, let last = h.last, last.t - first.t >= 0.25 else { return false }
        let n = Double(h.count)
        let tm = h.reduce(0.0) { $0 + $1.t } / n
        let rm = h.reduce(0.0) { $0 + $1.r } / n
        var num = 0.0
        var den = 0.0
        for p in h {
            num += (p.t - tm) * (p.r - rm)
            den += (p.t - tm) * (p.t - tm)
        }
        guard den > 1e-6, rm > 0 else { return false }
        let slope = num / den
        var sum = 0.0
        for p in h {
            let e = p.r - (rm + slope * (p.t - tm))
            sum += e * e
        }
        return (sum / n).squareRoot() / rm < 0.04
    }

    private static func clamp(_ v: Double) -> Double? {
        (v >= 1 && v <= 250) ? v : nil
    }

    /// Updates smoothed range and closing speed on `state` with a new sample.
    static func update(_ state: TrackState, rawRange: Double, time: Double) {
        if let prev = state.smoothedRange, abs(rawRange - prev) < prev * 0.5 {
            state.smoothedRange = prev * 0.65 + rawRange * 0.35
        } else {
            state.smoothedRange = rawRange
            state.rangeHistory.removeAll()
            state.smoothedClosing = nil
        }
        let range = state.smoothedRange ?? rawRange
        state.rangeHistory.append((time, range))
        state.rangeHistory.removeAll { time - $0.t > 1.0 }

        state.track.rangeM = range
        state.track.rangeStable = isSteady(state.rangeHistory.filter { time - $0.t <= 0.5 })

        let h = state.rangeHistory
        guard h.count >= 6, let first = h.first, let last = h.last, last.t - first.t >= 0.4 else { return }
        let n = Double(h.count)
        let tm = h.reduce(0.0) { $0 + $1.t } / n
        let rm = h.reduce(0.0) { $0 + $1.r } / n
        var num = 0.0
        var den = 0.0
        for p in h {
            num += (p.t - tm) * (p.r - rm)
            den += (p.t - tm) * (p.t - tm)
        }
        guard den > 1e-6 else { return }
        let closing = -(num / den)
        let smoothed = state.smoothedClosing.map { $0 * 0.8 + closing * 0.2 } ?? closing
        state.smoothedClosing = smoothed
        state.track.closingMps = smoothed
    }
}
