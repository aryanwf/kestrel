import Foundation
import CoreGraphics

/// Global image motion between consecutive frames by tracking a sparse grid of patches on a 1/8 scale grey image
/// (240x135 for 1080p). Block matching around a predicted position (the gyro rotation), sub-pixel refined, then a
/// robust similarity fit (translation + scale about the centre) of what is left over. Scale captures forward motion
/// (everything expands from the focus of expansion). About 0.5 ms for a 1080p frame; buffers are reused.
final class VisualMotion {
    struct Result {
        /// Residual in normalized frame units (after the predicted motion), and fractional scale.
        var tx: Double
        var ty: Double
        var s: Double
        var ok: Bool
        /// Sums of (gyro-predicted . measured) and (gyro-predicted . gyro-predicted) motion, in grey pixels squared.
        var gyroNum: Double
        var gyroDen: Double
    }

    private static let step = 8
    private static let patch = 16
    private static let radius = 5
    private static let spacing = 32

    private var gw = 0
    private var gh = 0
    private var prev: [UInt8] = []
    private var cur: [UInt8] = []
    private var hasPrev = false
    private var sad = [Int32](repeating: 0, count: 121)

    private var rx: [Double] = []
    private var ry: [Double] = []
    private var ex: [Double] = []
    private var ey: [Double] = []
    private var gx: [Double] = []
    private var gy: [Double] = []
    private var mx: [Double] = []
    private var my: [Double] = []

    init() {
        rx.reserveCapacity(64)
        ry.reserveCapacity(64)
        ex.reserveCapacity(64)
        ey.reserveCapacity(64)
        gx.reserveCapacity(64)
        gy.reserveCapacity(64)
        mx.reserveCapacity(64)
        my.reserveCapacity(64)
    }

    func reset() { hasPrev = false }

    /// Adds `view` as the newest frame and, if there is an older one, estimates the motion between them.
    /// `predict` maps a normalized point of the older frame to where it should be in the newer one (the search is
    /// centred there); `gyroPredict` is the pure gyro map, only used for the gain statistics.
    func process(_ view: PixelView, pts: Double, predict: ((CGPoint) -> CGPoint)?,
                 gyroPredict: ((CGPoint) -> CGPoint)?) -> Result? {
        let w = view.width / Self.step
        let h = view.height / Self.step
        guard w >= 96, h >= 96 else { return nil }
        if w != gw || h != gh {
            gw = w
            gh = h
            prev = [UInt8](repeating: 0, count: w * h)
            cur = [UInt8](repeating: 0, count: w * h)
            hasPrev = false
        }
        fillGrey(view)
        defer {
            swap(&prev, &cur)
            hasPrev = true
        }
        guard hasPrev else { return nil }
        return estimate(predict: predict, gyroPredict: gyroPredict)
    }

    /// Each grey pixel is the mean of four 2x2 green blocks inside its 8x8 cell.
    private func fillGrey(_ view: PixelView) {
        let w = gw
        let h = gh
        let bpr = view.bytesPerRow
        cur.withUnsafeMutableBufferPointer { out in
            for gy in 0..<h {
                let by = gy * 8
                let rowA = view.base + (by + 1) * bpr + 1
                let rowB = rowA + bpr
                let rowC = view.base + (by + 5) * bpr + 1
                let rowD = rowC + bpr
                var o = gy * w
                for gx in 0..<w {
                    let x1 = gx * 32 + 4
                    let x5 = x1 + 16
                    var sum = 0
                    sum += Int(rowA[x1]) + Int(rowA[x1 + 4])
                    sum += Int(rowB[x1]) + Int(rowB[x1 + 4])
                    sum += Int(rowA[x5]) + Int(rowA[x5 + 4])
                    sum += Int(rowB[x5]) + Int(rowB[x5 + 4])
                    sum += Int(rowC[x1]) + Int(rowC[x1 + 4])
                    sum += Int(rowD[x1]) + Int(rowD[x1 + 4])
                    sum += Int(rowC[x5]) + Int(rowC[x5 + 4])
                    sum += Int(rowD[x5]) + Int(rowD[x5 + 4])
                    out[o] = UInt8(truncatingIfNeeded: sum >> 4)
                    o += 1
                }
            }
        }
    }

    private func estimate(predict: ((CGPoint) -> CGPoint)?, gyroPredict: ((CGPoint) -> CGPoint)?) -> Result {
        let W = gw
        let H = gh
        let P = Self.patch
        let R = Self.radius
        let half = P / 2
        let side = 2 * R + 1
        let margin = R + half + 2
        let Wd = Double(W)
        let Hd = Double(H)

        rx.removeAll(keepingCapacity: true)
        ry.removeAll(keepingCapacity: true)
        ex.removeAll(keepingCapacity: true)
        ey.removeAll(keepingCapacity: true)
        gx.removeAll(keepingCapacity: true)
        gy.removeAll(keepingCapacity: true)
        mx.removeAll(keepingCapacity: true)
        my.removeAll(keepingCapacity: true)

        let nx = max(1, (W - 2 * margin) / Self.spacing + 1)
        let ny = max(1, (H - 2 * margin) / Self.spacing + 1)
        let startX = (W - (nx - 1) * Self.spacing) / 2
        let startY = (H - (ny - 1) * Self.spacing) / 2

        prev.withUnsafeBufferPointer { pp in
            cur.withUnsafeBufferPointer { cp in
                for j in 0..<ny {
                    let cyI = startY + j * Self.spacing
                    for i in 0..<nx {
                        let cxI = startX + i * Self.spacing
                        let norm = CGPoint(x: Double(cxI) / Wd, y: Double(cyI) / Hd)
                        var pcx = Double(cxI)
                        var pcy = Double(cyI)
                        if let predict {
                            let p = predict(norm)
                            pcx = Double(p.x) * Wd
                            pcy = Double(p.y) * Hd
                        }
                        let ipx = Int(pcx.rounded())
                        let ipy = Int(pcy.rounded())
                        guard ipx - half - R >= 0, ipx + half + R <= W, ipy - half - R >= 0, ipy + half + R <= H else { continue }

                        let x0 = cxI - half
                        let y0 = cyI - half
                        guard x0 >= 0, y0 >= 0, x0 + P <= W, y0 + P <= H else { continue }

                        // Enough texture to lock onto.
                        var grad = 0
                        for r in 0..<(P - 1) {
                            let base = (y0 + r) * W + x0
                            for c in 0..<(P - 1) {
                                let v = Int(pp[base + c])
                                grad += abs(Int(pp[base + c + 1]) - v) + abs(Int(pp[base + c + W]) - v)
                            }
                        }
                        guard Double(grad) / Double((P - 1) * (P - 1)) >= 2.5 else { continue }

                        var best = Int32.max
                        var bestIdx = 0
                        var total = 0
                        for oy in -R...R {
                            for ox in -R...R {
                                let cx0 = ipx - half + ox
                                let cy0 = ipy - half + oy
                                var s: Int32 = 0
                                var r = 0
                                while r < P {
                                    let a = (y0 + r) * W + x0
                                    let b = (cy0 + r) * W + cx0
                                    for c in 0..<P {
                                        s += Int32(abs(Int(pp[a + c]) - Int(cp[b + c])))
                                    }
                                    r += 2
                                }
                                let idx = (oy + R) * side + (ox + R)
                                sad[idx] = s
                                total += Int(s)
                                if s < best {
                                    best = s
                                    bestIdx = idx
                                }
                            }
                        }
                        let mean = Double(total) / Double(side * side)
                        let samples = Double(P * (P / 2))
                        guard Double(best) / samples <= 18, Double(best) <= 0.8 * mean else { continue }

                        let bx = bestIdx % side
                        let by = bestIdx / side
                        var fx = 0.0
                        var fy = 0.0
                        if bx > 0, bx < side - 1 {
                            let l = Double(sad[bestIdx - 1])
                            let c = Double(best)
                            let r = Double(sad[bestIdx + 1])
                            let den = l - 2 * c + r
                            if den > 1e-6 { fx = max(-0.5, min(0.5, (l - r) / (2 * den))) }
                        }
                        if by > 0, by < side - 1 {
                            let u = Double(sad[bestIdx - side])
                            let c = Double(best)
                            let d = Double(sad[bestIdx + side])
                            let den = u - 2 * c + d
                            if den > 1e-6 { fy = max(-0.5, min(0.5, (u - d) / (2 * den))) }
                        }
                        let foundX = Double(ipx + bx - R) + fx
                        let foundY = Double(ipy + by - R) + fy

                        rx.append(foundX - pcx)
                        ry.append(foundY - pcy)
                        ex.append(Double(cxI) - Wd / 2)
                        ey.append(Double(cyI) - Hd / 2)
                        mx.append(foundX - Double(cxI))
                        my.append(foundY - Double(cyI))
                        if let gyroPredict {
                            let g = gyroPredict(norm)
                            gx.append(Double(g.x) * Wd - Double(cxI))
                            gy.append(Double(g.y) * Hd - Double(cyI))
                        } else {
                            gx.append(0)
                            gy.append(0)
                        }
                    }
                }
            }
        }

        let n = rx.count
        guard n >= 8 else {
            return Result(tx: 0, ty: 0, s: 0, ok: false, gyroNum: 0, gyroDen: 0)
        }
        let f = robustFit()
        let ok = f.inliers >= max(6, n / 2) && abs(f.s) < 0.15
        var num = 0.0
        var den = 0.0
        if ok {
            for k in 0..<n where f.inlier[k] {
                num += gx[k] * mx[k] + gy[k] * my[k]
                den += gx[k] * gx[k] + gy[k] * gy[k]
            }
        }
        return Result(tx: f.tx / Wd, ty: f.ty / Hd, s: f.s, ok: ok, gyroNum: num, gyroDen: den)
    }

    private struct Fit {
        var tx = 0.0
        var ty = 0.0
        var s = 0.0
        var inliers = 0
        var inlier: [Bool] = []
    }

    private static func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        return s.isEmpty ? 0 : s[s.count / 2]
    }

    /// r_i = t + s * e_i with Cauchy weights (a few iterations), starting from the median so that outliers (moving
    /// cars, mismatches) do not drag the estimate.
    private func robustFit() -> Fit {
        let n = rx.count
        var tx = Self.median(rx)
        var ty = Self.median(ry)
        var s = 0.0
        let tau = 1.0
        for _ in 0..<4 {
            var sw = 0.0, swx = 0.0, swy = 0.0, swee = 0.0
            var bx = 0.0, by = 0.0, bs = 0.0
            for k in 0..<n {
                let dx = rx[k] - tx - s * ex[k]
                let dy = ry[k] - ty - s * ey[k]
                let w = 1 / (1 + (dx * dx + dy * dy) / (tau * tau))
                sw += w
                swx += w * ex[k]
                swy += w * ey[k]
                swee += w * (ex[k] * ex[k] + ey[k] * ey[k])
                bx += w * rx[k]
                by += w * ry[k]
                bs += w * (ex[k] * rx[k] + ey[k] * ry[k])
            }
            guard sw > 1e-9 else { break }
            // Eliminate t from the normal equations, then solve for the scale.
            let denom = swee - (swx * swx + swy * swy) / sw
            if denom > 1e-6 {
                s = max(-0.2, min(0.2, (bs - (swx * bx + swy * by) / sw) / denom))
            } else {
                s = 0
            }
            tx = (bx - swx * s) / sw
            ty = (by - swy * s) / sw
        }
        var fit = Fit(tx: tx, ty: ty, s: s)
        fit.inlier = [Bool](repeating: false, count: n)
        for k in 0..<n {
            let dx = rx[k] - tx - s * ex[k]
            let dy = ry[k] - ty - s * ey[k]
            if dx * dx + dy * dy < 2.25 {
                fit.inlier[k] = true
                fit.inliers += 1
            }
        }
        return fit
    }
}