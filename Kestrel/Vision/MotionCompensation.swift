import Foundation
import CoreGraphics
import CoreMotion
import CoreVideo
import QuartzCore

// MARK: - Small maths

struct Mat3 {
    var a: Double, b: Double, c: Double
    var d: Double, e: Double, f: Double
    var g: Double, h: Double, i: Double

    static let identity = Mat3(a: 1, b: 0, c: 0, d: 0, e: 1, f: 0, g: 0, h: 0, i: 1)

    var transposed: Mat3 { Mat3(a: a, b: d, c: g, d: b, e: e, f: h, g: c, h: f, i: i) }

    static func * (l: Mat3, r: Mat3) -> Mat3 {
        Mat3(
            a: l.a * r.a + l.b * r.d + l.c * r.g, b: l.a * r.b + l.b * r.e + l.c * r.h, c: l.a * r.c + l.b * r.f + l.c * r.i,
            d: l.d * r.a + l.e * r.d + l.f * r.g, e: l.d * r.b + l.e * r.e + l.f * r.h, f: l.d * r.c + l.e * r.f + l.f * r.i,
            g: l.g * r.a + l.h * r.d + l.i * r.g, h: l.g * r.b + l.h * r.e + l.i * r.h, i: l.g * r.c + l.h * r.f + l.i * r.i
        )
    }

    @inline(__always) func apply(_ x: Double, _ y: Double, _ z: Double) -> (Double, Double, Double) {
        (a * x + b * y + c * z, d * x + e * y + f * z, g * x + h * y + i * z)
    }
}

/// Unit quaternion (Hamilton convention), device-to-reference rotation.
struct Quat {
    var w = 1.0
    var x = 0.0
    var y = 0.0
    var z = 0.0

    static let identity = Quat()

    static func * (l: Quat, r: Quat) -> Quat {
        Quat(
            w: l.w * r.w - l.x * r.x - l.y * r.y - l.z * r.z,
            x: l.w * r.x + l.x * r.w + l.y * r.z - l.z * r.y,
            y: l.w * r.y - l.x * r.z + l.y * r.w + l.z * r.x,
            z: l.w * r.z + l.x * r.y - l.y * r.x + l.z * r.w
        )
    }

    var conjugate: Quat { Quat(w: w, x: -x, y: -y, z: -z) }

    var normalized: Quat {
        let n = (w * w + x * x + y * y + z * z).squareRoot()
        guard n > 1e-12 else { return .identity }
        return Quat(w: w / n, x: x / n, y: y / n, z: z / n)
    }

    /// Rotation by the vector `v` (axis * angle, radians).
    static func exp(_ vx: Double, _ vy: Double, _ vz: Double) -> Quat {
        let angle = (vx * vx + vy * vy + vz * vz).squareRoot()
        if angle < 1e-12 { return Quat(w: 1, x: vx / 2, y: vy / 2, z: vz / 2) }
        let half = angle / 2
        let s = sin(half) / angle
        return Quat(w: cos(half), x: vx * s, y: vy * s, z: vz * s)
    }

    static func nlerp(_ p: Quat, _ q: Quat, _ t: Double) -> Quat {
        let dot = p.w * q.w + p.x * q.x + p.y * q.y + p.z * q.z
        let sign = dot < 0 ? -1.0 : 1.0
        return Quat(
            w: p.w + (sign * q.w - p.w) * t, x: p.x + (sign * q.x - p.x) * t,
            y: p.y + (sign * q.y - p.y) * t, z: p.z + (sign * q.z - p.z) * t
        ).normalized
    }

    var rotationMatrix: Mat3 {
        Mat3(
            a: 1 - 2 * (y * y + z * z), b: 2 * (x * y - w * z), c: 2 * (x * z + w * y),
            d: 2 * (x * y + w * z), e: 1 - 2 * (x * x + z * z), f: 2 * (y * z - w * x),
            g: 2 * (x * z - w * y), h: 2 * (y * z + w * x), i: 1 - 2 * (x * x + y * y)
        )
    }
}

// MARK: - Gyro

/// Device attitude at 100 Hz from Core Motion, integrated from the bias-corrected rotation rate. Only relative
/// rotations between two instants are used, so the arbitrary reference and slow drift do not matter.
///
/// Clocks: `CMDeviceMotion.timestamp` counts seconds since boot, like `CACurrentMediaTime()` and the camera's
/// sample-buffer presentation timestamps (host time clock). If a device ever reports a different base, the offset is
/// measured from the first sample.
final class MotionService {
    static let shared = MotionService()

    private struct Sample {
        var t: Double
        var q: Quat
        var wx: Double
        var wy: Double
        var wz: Double
    }

    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var samples: [Sample] = []
    private var current = Quat.identity
    private var lastT = 0.0
    private var lastW = (0.0, 0.0, 0.0)
    private var clockOffset = 0.0
    private var calibrated = false
    private var angle = 90.0

    private init() {
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        queue.name = "kestrel.motion"
        samples.reserveCapacity(700)
    }

    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 100
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let motion else { return }
            self?.ingest(motion)
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        lock.lock()
        lastT = 0
        lock.unlock()
    }

    /// Rotation of the frames we analyse relative to the sensor's native orientation: 0, 90, 180 or 270 (90 is portrait).
    var captureAngle: Double {
        lock.lock()
        defer { lock.unlock() }
        return angle
    }

    func setCaptureAngle(_ degrees: Double) {
        lock.lock()
        angle = degrees
        lock.unlock()
    }

    private func ingest(_ motion: CMDeviceMotion) {
        lock.lock()
        defer { lock.unlock() }
        if !calibrated {
            let delta = CACurrentMediaTime() - motion.timestamp
            clockOffset = abs(delta) > 0.5 ? delta : 0
            calibrated = true
        }
        let t = motion.timestamp + clockOffset
        let r = motion.rotationRate
        if lastT > 0 {
            let dt = t - lastT
            if dt > 0, dt < 0.1 {
                // Trapezoid: mean of the previous and the new rate over the step.
                let q = Quat.exp((lastW.0 + r.x) / 2 * dt, (lastW.1 + r.y) / 2 * dt, (lastW.2 + r.z) / 2 * dt)
                current = (current * q).normalized
            }
        }
        lastT = t
        lastW = (r.x, r.y, r.z)
        samples.append(Sample(t: t, q: current, wx: r.x, wy: r.y, wz: r.z))
        if samples.count > 600 { samples.removeFirst(200) }
    }

    /// Attitude at `t`; interpolated, or extrapolated by up to 0.1 s past the newest sample. Lock must be held.
    private func attitude(at t: Double) -> Quat? {
        guard let first = samples.first, let last = samples.last else { return nil }
        if t >= last.t {
            let dt = t - last.t
            if dt > 0.1 { return nil }
            return (last.q * Quat.exp(last.wx * dt, last.wy * dt, last.wz * dt)).normalized
        }
        if t < first.t { return nil }
        var lo = 0
        var hi = samples.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if samples[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = samples[lo]
        let b = samples[hi]
        let span = b.t - a.t
        return span > 1e-9 ? Quat.nlerp(a.q, b.q, (t - a.t) / span) : a.q
    }

    /// Rotation that maps a direction in the device frame at `t0` to the device frame at `t1`. Nil when there is no data.
    func relativeRotation(from t0: Double, to t1: Double) -> Quat? {
        lock.lock()
        defer { lock.unlock() }
        guard let q0 = attitude(at: t0), let q1 = attitude(at: t1) else { return nil }
        return q1.conjugate * q0
    }
}

// MARK: - Frame motion

/// Pinhole camera of the upright frame: focal length in frame pixels, and the frame size.
struct FrameIntrinsics {
    var focal = 1000.0
    var width = 1080.0
    var height = 1920.0
}

/// Camera motion between two instants, as a map on normalized frame coordinates (top-left origin): first the
/// rotation seen by the gyro (a homography), then a small similarity (translation + scale about the centre) measured
/// from the images.
struct FrameMotion {
    var gyro: Mat3?
    var intrinsics = FrameIntrinsics()
    /// Residual translation (normalized units) and fractional scale after the gyro rotation.
    var tx = 0.0
    var ty = 0.0
    var scale = 0.0
    /// Seconds between the two instants.
    var dt = 0.0
    var visualOK = false

    /// How far the frame centre moves, in normalized units.
    private(set) var shift = 0.0
    private(set) var isActive = false

    init(gyro: Mat3? = nil, intrinsics: FrameIntrinsics = FrameIntrinsics(), tx: Double = 0, ty: Double = 0,
         scale: Double = 0, dt: Double = 0, visualOK: Bool = false) {
        self.gyro = gyro
        self.intrinsics = intrinsics
        self.tx = tx
        self.ty = ty
        self.scale = scale
        self.dt = dt
        self.visualOK = visualOK
        isActive = gyro != nil || abs(tx) > 1e-6 || abs(ty) > 1e-6 || abs(scale) > 1e-6
        if isActive {
            let c = map(CGPoint(x: 0.5, y: 0.5))
            shift = hypot(Double(c.x) - 0.5, Double(c.y) - 0.5)
        }
    }

    var gyroOK: Bool { gyro != nil }

    func map(_ p: CGPoint) -> CGPoint {
        var x = Double(p.x)
        var y = Double(p.y)
        if let g = gyro {
            let f = intrinsics.focal
            let a = (x - 0.5) * intrinsics.width / f
            let b = -(y - 0.5) * intrinsics.height / f
            let v = g.apply(a, b, 1)
            if v.2 > 0.2 {
                x = 0.5 + (v.0 / v.2) * f / intrinsics.width
                y = 0.5 - (v.1 / v.2) * f / intrinsics.height
            }
        }
        x = 0.5 + (x - 0.5) * (1 + scale) + tx
        y = 0.5 + (y - 0.5) * (1 + scale) + ty
        return CGPoint(x: x, y: y)
    }

    /// Where the content of `rect` is after the camera moved.
    func apply(to rect: CGRect) -> CGRect {
        guard isActive else { return rect }
        let c = map(CGPoint(x: rect.midX, y: rect.midY))
        let l = map(CGPoint(x: rect.minX, y: rect.midY))
        let r = map(CGPoint(x: rect.maxX, y: rect.midY))
        let t = map(CGPoint(x: rect.midX, y: rect.minY))
        let b = map(CGPoint(x: rect.midX, y: rect.maxY))
        let w = abs(r.x - l.x)
        let h = abs(b.y - t.y)
        guard w > 1e-5, h > 1e-5 else { return rect }
        return CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
    }
}

/// Process-wide camera ego-motion, so any view can keep a box on its object between detections:
/// rotation from the gyro for the exact interval, plus the image-registration residual extrapolated at its last rate.
final class EgoMotion {
    static let shared = EgoMotion()

    private let lock = NSLock()
    private var intrinsics = FrameIntrinsics()
    private var haveIntrinsics = false
    private var trusted = true
    private var rate = (tx: 0.0, ty: 0.0, s: 0.0)
    private var cacheKey = (t0: -1.0, elapsed: -1.0)
    private var cacheValue = FrameMotion()

    func setIntrinsics(focal: Double, size: CGSize) {
        lock.lock()
        let new = FrameIntrinsics(focal: focal, width: Double(size.width), height: Double(size.height))
        if new.focal != intrinsics.focal || new.width != intrinsics.width || new.height != intrinsics.height || !haveIntrinsics {
            intrinsics = new
            haveIntrinsics = true
            cacheKey = (-1, -1)
        }
        lock.unlock()
    }

    /// Latest image-registration residual per second, and whether the gyro agrees with the images.
    func setVisual(rate new: (tx: Double, ty: Double, s: Double), gyroTrusted: Bool) {
        lock.lock()
        rate = new
        trusted = gyroTrusted
        cacheKey = (-1, -1)
        lock.unlock()
    }

    var gyroTrusted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return trusted
    }

    func currentIntrinsics() -> FrameIntrinsics {
        lock.lock()
        defer { lock.unlock() }
        return intrinsics
    }

    /// Homography of the camera-coordinate plane (focal units) for the rotation between two instants.
    ///
    /// The upright frame's axes in the device frame: right = (cos p, sin p, 0), up = (-sin p, cos p, 0) with
    /// p = captureAngle - 90 degrees (portrait: right = +x, up = +y); the camera looks along -z.
    func gyroMatrix(from t0: Double, to t1: Double) -> Mat3? {
        guard let q = MotionService.shared.relativeRotation(from: t0, to: t1) else { return nil }
        let m = q.rotationMatrix
        let p = (MotionService.shared.captureAngle - 90) * .pi / 180
        let cp = cos(p)
        let sp = sin(p)
        // Columns: right, up, forward (-z).
        let basis = Mat3(a: cp, b: -sp, c: 0, d: sp, e: cp, f: 0, g: 0, h: 0, i: -1)
        return basis.transposed * m * basis
    }

    /// Motion from the frame captured at `t0` to `elapsed` seconds later.
    func motion(from t0: Double, elapsed: Double) -> FrameMotion {
        lock.lock()
        if cacheKey.t0 == t0, cacheKey.elapsed == elapsed { defer { lock.unlock() }; return cacheValue }
        let intr = intrinsics
        let useGyro = trusted && haveIntrinsics
        let r = rate
        lock.unlock()

        let g = useGyro ? gyroMatrix(from: t0, to: t0 + elapsed) : nil
        let m = FrameMotion(gyro: g, intrinsics: intr, tx: r.tx * elapsed, ty: r.ty * elapsed, scale: r.s * elapsed,
                            dt: elapsed, visualOK: true)

        lock.lock()
        cacheKey = (t0, elapsed)
        cacheValue = m
        lock.unlock()
        return m
    }

    /// Moves a box from where it was at capture time `time` to where the object is `elapsed` seconds later.
    func warp(_ rect: CGRect, from time: Double, elapsed: Double) -> CGRect {
        motion(from: time, elapsed: elapsed).apply(to: rect)
    }
}

// MARK: - Per-frame estimator

/// Combines the gyro and image registration into the `FrameMotion` between consecutive analysed frames.
/// Analysis queue only.
final class MotionCompensator {
    private let visual = VisualMotion()
    private var prevPts: Double?
    private var visualPts: Double?
    private var frameCount = 0
    private var visualMsAverage = 0.0
    private var rate = (tx: 0.0, ty: 0.0, s: 0.0)
    private var applied = (tx: 0.0, ty: 0.0, s: 0.0)
    private var gainNum = 0.0
    private var gainDen = 0.0
    /// Same statistics over a window of about six measurements, to catch a gyro that points the wrong way quickly.
    private var gainNumFast = 0.0
    private var gainDenFast = 0.0
    private var trusted = true

    /// Debug readout.
    private(set) var gyroGain = 1.0
    private(set) var visualMs = 0.0
    private(set) var lastVisualOK = false

    /// Motion from the previously analysed frame to this one.
    func update(buffer: CVPixelBuffer, pts: Double, frameSize: CGSize, focal: Double?, allowVisual: Bool) -> FrameMotion {
        guard let focal else {
            reset()
            return FrameMotion()
        }
        let ego = EgoMotion.shared
        ego.setIntrinsics(focal: focal, size: frameSize)
        let intr = FrameIntrinsics(focal: focal, width: Double(frameSize.width), height: Double(frameSize.height))
        defer { prevPts = pts }

        guard let prev = prevPts, pts - prev > 0.001, pts - prev < 0.3 else {
            visualPts = nil
            if allowVisual { _ = estimateVisual(buffer, pts: pts, gyroFrom: nil, intr: intr) }
            return FrameMotion(intrinsics: intr)
        }
        let dt = pts - prev
        frameCount += 1
        let rawGyro = MotionService.shared.isAvailable ? ego.gyroMatrix(from: prev, to: pts) : nil
        let useGyro = trusted && rawGyro != nil

        var tx = rate.tx * dt
        var ty = rate.ty * dt
        var s = rate.s * dt
        var ok = false

        let run = allowVisual && (visualMsAverage < 1.5 || frameCount % 2 == 0)
        if run {
            let from = visualPts ?? prev
            let gyroSpan = from == prev ? rawGyro : ego.gyroMatrix(from: from, to: pts)
            if let r = estimateVisual(buffer, pts: pts, gyroFrom: (from, gyroSpan), intr: intr) {
                let span = pts - from
                if r.ok, span > 0.001 {
                    // Net of what was already applied for skipped frames since the last measurement.
                    tx = r.tx - applied.tx
                    ty = r.ty - applied.ty
                    s = r.s - applied.s
                    let a = 0.6
                    rate = (rate.tx + (r.tx / span - rate.tx) * a, rate.ty + (r.ty / span - rate.ty) * a,
                            rate.s + (r.s / span - rate.s) * a)
                    ok = true
                } else {
                    rate = (rate.tx * 0.5, rate.ty * 0.5, rate.s * 0.5)
                    tx = rate.tx * dt
                    ty = rate.ty * dt
                    s = rate.s * dt
                }
                applied = (0, 0, 0)
            }
        } else {
            applied = (applied.tx + tx, applied.ty + ty, applied.s + s)
        }
        lastVisualOK = ok

        // Visual says the gyro disagrees (wrong axis mapping, bad scale): stop using it and rely on the images.
        trusted = gyroTrustedNow()
        ego.setVisual(rate: rate, gyroTrusted: trusted)

        return FrameMotion(gyro: useGyro ? rawGyro : nil, intrinsics: intr, tx: tx, ty: ty, scale: s, dt: dt, visualOK: ok)
    }

    private func gyroTrustedNow() -> Bool {
        // Opposite sign or more than 2.5x the predicted motion for the last few measurements: drop the gyro now.
        if gainDenFast > 120 {
            let f = gainNumFast / gainDenFast
            let ok = trusted ? (f > 0.1 && f < 2.5) : (f > 0.4 && f < 1.8)
            if !ok {
                gyroGain = f
                return false
            }
        }
        // Not enough evidence yet: keep trusting. Otherwise the images should see about the motion the gyro predicts.
        guard gainDen > 400 else { return true }
        let g = gainNum / gainDen
        gyroGain = g
        return trusted ? (g > 0.4 && g < 2.0) : (g > 0.6 && g < 1.6)
    }

    private struct VisualResult {
        var tx: Double
        var ty: Double
        var s: Double
        var ok: Bool
    }

    /// Residual (normalized) of the images after the gyro prediction over [from, pts].
    private func estimateVisual(_ buffer: CVPixelBuffer, pts: Double, gyroFrom: (Double, Mat3?)?, intr: FrameIntrinsics) -> VisualResult? {
        let start = CACurrentMediaTime()
        let gyro: Mat3? = gyroFrom?.1
        let rawPredicted: FrameMotion? = gyro.map { FrameMotion(gyro: $0, intrinsics: intr) }
        let predicted: FrameMotion? = trusted ? rawPredicted : nil
        let predictFn: ((CGPoint) -> CGPoint)? = predicted.map { m in { (p: CGPoint) -> CGPoint in m.map(p) } }
        let gyroFn: ((CGPoint) -> CGPoint)? = rawPredicted.map { m in { (p: CGPoint) -> CGPoint in m.map(p) } }
        let result: VisualMotion.Result? = PixelAnalysis.withPixels(buffer) { view in
            visual.process(view, pts: pts, predict: predictFn, gyroPredict: gyroFn)
        } ?? nil
        visualPts = pts
        let ms = (CACurrentMediaTime() - start) * 1000
        visualMs = ms
        visualMsAverage += (ms - visualMsAverage) * 0.1
        guard let r = result else { return nil }
        if r.gyroDen > 0 {
            gainNum = gainNum * 0.97 + r.gyroNum
            gainDen = gainDen * 0.97 + r.gyroDen
            gainNumFast = gainNumFast * 0.85 + r.gyroNum
            gainDenFast = gainDenFast * 0.85 + r.gyroDen
            _ = gyroTrustedNow()
        }
        return VisualResult(tx: r.tx, ty: r.ty, s: r.s, ok: r.ok)
    }

    /// Gyro-only fallback state after a long gap or a change of lens.
    func reset() {
        prevPts = nil
        visualPts = nil
        rate = (0, 0, 0)
        applied = (0, 0, 0)
        visual.reset()
        EgoMotion.shared.setVisual(rate: rate, gyroTrusted: trusted)
    }
}
