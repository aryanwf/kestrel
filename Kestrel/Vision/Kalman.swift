import Foundation
import CoreGraphics

/// Constant-velocity Kalman filter for one scalar: state (position, velocity), covariance [ppp ppv; ppv pvv].
struct KalmanAxis {
    var p = 0.0
    var v = 0.0
    var ppp = 0.0
    var ppv = 0.0
    var pvv = 0.0

    /// `accel` is the standard deviation of the (white) acceleration, in units per second squared.
    mutating func predict(dt: Double, accel: Double) {
        let dt2 = dt * dt
        let q = accel * accel
        let nppp = ppp + 2 * dt * ppv + dt2 * pvv + q * dt2 * dt2 / 4
        let nppv = ppv + dt * pvv + q * dt2 * dt / 2
        let npvv = pvv + q * dt2
        p += v * dt
        ppp = nppp
        ppv = nppv
        pvv = npvv
    }

    mutating func update(_ z: Double, variance r: Double) {
        let s = ppp + r
        guard s > 1e-12 else { return }
        let kp = ppp / s
        let kv = ppv / s
        let y = z - p
        p += kp * y
        v += kv * y
        let nppp = (1 - kp) * ppp
        let nppv = (1 - kp) * ppv
        let npvv = pvv - kv * ppv
        ppp = nppp
        ppv = nppv
        pvv = max(npvv, 1e-9)
    }
}

/// Box state in normalized frame coordinates: centre (x, y) and size (w, h), each with a velocity.
/// Noise scales with the box size, so small far-away boxes are as smooth as big close ones.
struct BoxKalman {
    /// Measurement noise of the box centre as a fraction of the box size.
    static let measurementSigma = 0.05
    /// Measurement noise of the box width and height. Detector boxes breathe by a few percent from frame to frame
    /// even on a still object, much more than the centre moves, so size is trusted less than position.
    static let sizeMeasurementSigma = 0.10
    /// Acceleration noise for the centre and for the size, in box sizes per second squared. Sizes change slowly
    /// (an approaching car grows smoothly), so a low value stops the box from pumping.
    static let centreAccel = 8.0
    static let sizeAccel = 0.5
    static let minSize = 0.003

    var x = KalmanAxis()
    var y = KalmanAxis()
    var w = KalmanAxis()
    var h = KalmanAxis()

    init(rect: CGRect) {
        let sw = max(Double(rect.width), Self.minSize)
        let sh = max(Double(rect.height), Self.minSize)
        x.p = Double(rect.midX)
        y.p = Double(rect.midY)
        w.p = sw
        h.p = sh
        let sig = Self.measurementSigma
        x.ppp = pow(sig * sw, 2)
        y.ppp = pow(sig * sh, 2)
        w.ppp = pow(Self.sizeMeasurementSigma * sw, 2)
        h.ppp = pow(Self.sizeMeasurementSigma * sh, 2)
        x.pvv = pow(1.0 * sw, 2)
        y.pvv = pow(1.0 * sh, 2)
        w.pvv = pow(0.4 * sw, 2)
        h.pvv = pow(0.4 * sh, 2)
    }

    var rect: CGRect {
        CGRect(x: x.p - w.p / 2, y: y.p - h.p / 2, width: w.p, height: h.p)
    }

    mutating func predict(dt: Double) {
        let sw = max(w.p, Self.minSize)
        let sh = max(h.p, Self.minSize)
        x.predict(dt: dt, accel: Self.centreAccel * sw)
        y.predict(dt: dt, accel: Self.centreAccel * sh)
        w.predict(dt: dt, accel: Self.sizeAccel * sw)
        h.predict(dt: dt, accel: Self.sizeAccel * sh)
        w.p = max(w.p, Self.minSize)
        h.p = max(h.p, Self.minSize)
    }

    /// Moves the state to `r` (camera motion compensation) without touching velocities or covariances.
    mutating func move(to r: CGRect) {
        x.p = Double(r.midX)
        y.p = Double(r.midY)
        w.p = max(Double(r.width), Self.minSize)
        h.p = max(Double(r.height), Self.minSize)
    }

    /// Adds position / size uncertainty (the ego-motion estimate is not perfect).
    mutating func inflate(shift: Double, scale: Double) {
        let sx = max(w.p, Self.minSize)
        let sy = max(h.p, Self.minSize)
        x.ppp += pow(shift, 2)
        y.ppp += pow(shift, 2)
        w.ppp += pow(scale * sx, 2)
        h.ppp += pow(scale * sy, 2)
    }

    /// `noise` multiplies the measurement sigma (1 for a confident detection, more for a weak one).
    mutating func update(rect r: CGRect, noise: Double) {
        let sw = max(Double(r.width), Self.minSize)
        let sh = max(Double(r.height), Self.minSize)
        let sig = Self.measurementSigma * noise
        x.update(Double(r.midX), variance: pow(sig * sw, 2))
        y.update(Double(r.midY), variance: pow(sig * sh, 2))
        let sizeSig = Self.sizeMeasurementSigma * noise
        w.update(sw, variance: pow(sizeSig * sw, 2))
        h.update(sh, variance: pow(sizeSig * sh, 2))
        w.p = max(w.p, Self.minSize)
        h.p = max(h.p, Self.minSize)
    }

    mutating func damp(_ factor: Double) {
        x.v *= factor
        y.v *= factor
        w.v *= factor
        h.v *= factor
    }
}

/// Optimal assignment on a dense cost matrix (Kuhn-Munkres with potentials, O(n^2 m)). Track and detection counts
/// here are small (tens), so this is a fraction of a millisecond; greedy matching would swap ids in crowds.
enum Hungarian {
    /// `cost` is row-major `rows * cols`. Returns the column assigned to each row, or -1.
    static func solve(cost: [Double], rows: Int, cols: Int) -> [Int] {
        guard rows > 0, cols > 0 else { return [Int](repeating: -1, count: rows) }
        if rows <= cols {
            return solveWide(cost: cost, n: rows, m: cols, transposed: false)
        }
        var t = [Double](repeating: 0, count: cost.count)
        for r in 0..<rows { for c in 0..<cols { t[c * rows + r] = cost[r * cols + c] } }
        let colToRow = solveWide(cost: t, n: cols, m: rows, transposed: false)
        var out = [Int](repeating: -1, count: rows)
        for (c, r) in colToRow.enumerated() where r >= 0 { out[r] = c }
        return out
    }

    private static func solveWide(cost: [Double], n: Int, m: Int, transposed: Bool) -> [Int] {
        let inf = Double.greatestFiniteMagnitude / 4
        var u = [Double](repeating: 0, count: n + 1)
        var v = [Double](repeating: 0, count: m + 1)
        var p = [Int](repeating: 0, count: m + 1)
        var way = [Int](repeating: 0, count: m + 1)
        for i in 1...n {
            p[0] = i
            var j0 = 0
            var minv = [Double](repeating: inf, count: m + 1)
            var used = [Bool](repeating: false, count: m + 1)
            repeat {
                used[j0] = true
                let i0 = p[j0]
                var delta = inf
                var j1 = 0
                for j in 1...m where !used[j] {
                    let cur = cost[(i0 - 1) * m + (j - 1)] - u[i0] - v[j]
                    if cur < minv[j] {
                        minv[j] = cur
                        way[j] = j0
                    }
                    if minv[j] < delta {
                        delta = minv[j]
                        j1 = j
                    }
                }
                for j in 0...m {
                    if used[j] {
                        u[p[j]] += delta
                        v[j] -= delta
                    } else {
                        minv[j] -= delta
                    }
                }
                j0 = j1
            } while p[j0] != 0
            repeat {
                let j1 = way[j0]
                p[j0] = p[j1]
                j0 = j1
            } while j0 != 0
        }
        var ans = [Int](repeating: -1, count: n)
        for j in 1...m where p[j] != 0 { ans[p[j] - 1] = j - 1 }
        return ans
    }
}
