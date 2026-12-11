import SwiftUI
import QuartzCore

extension SettingsKey {

    static let boxSmoothing = "boxSmoothing"

    static let boxLatencyMs = "boxLatencyMs"
}

enum HUDEase {

    static func out(_ x: Double) -> Double {
        let k = 1 - min(max(x, 0), 1)
        return 1 - k * k * k
    }
}

struct DisplayTrack {
    let track: Track
    let state: DisplayState

    let rect: CGRect

    let alpha: Double

    let scale: CGFloat

    let arm: CGFloat
    let tabAlpha: Double

    let tabSlide: CGFloat

    let flash: Double

    let drawIn: Double
    let moving: Double
}

final class DisplayState {

    struct Params {
        var centreBase = 5.0
        var centreSpeed = 14.0
        var centreError = 15.0
        var sizeBase = 4.0
        var sizeSpeed = 6.0
        var sizeError = 6.0

        var snapError = 1.2
        var snapRate = 40.0

        var parkedSpeed = 0.06
        var parkedError = 0.04
        var parkedRate = 2.2
    }

    static let trailCapacity = 16
    private static let trailInterval = 1.0 / 30
    private static let movingEnter = 0.08
    private static let movingExit = 0.045
    private static let movingFull = 0.14

    var track: Track?
    var appearSeconds = 0.2
    private(set) var movingAmount = 0.0
    private var isMoving = false
    private var relativeVelocity = SIMD2<Double>(repeating: 0)
    private(set) var trailCount = 0
    private var trailHead = 0
    private var trailPoints = [SIMD2<Double>](repeating: .zero, count: DisplayState.trailCapacity)
    private var trailTimes = [Double](repeating: 0, count: DisplayState.trailCapacity)
    private var lastTrailSample = 0.0
    private var x = SIMD4<Double>(repeating: 0)
    private var v = SIMD4<Double>(repeating: 0)
    private var prevTarget = SIMD4<Double>(repeating: 0)
    private var started = false

    private(set) var appear = 0.0

    private(set) var hide = 0.0

    private var labelKey = ""
    private var labelText = ""
    private var labelPrevious = ""
    private var labelChanged = -10.0
    private var labelUpdated = -10.0
    private var slots: [Int: (text: String, time: Double)] = [:]

    var rect: CGRect {
        CGRect(x: x[0] - x[2] / 2, y: x[1] - x[3] / 2, width: x[2], height: x[3])
    }

    func reset() {
        started = false
        trailCount = 0
        movingAmount = 0
        isMoving = false
        relativeVelocity = .zero
    }

    var velocity: CGVector { CGVector(dx: relativeVelocity[0], dy: relativeVelocity[1]) }

    private static func egoVelocity(_ ego: FrameMotion, at p: SIMD2<Double>) -> SIMD2<Double> {
        guard ego.isActive, ego.dt > 0.001 else { return .zero }
        let moved = ego.map(CGPoint(x: p[0], y: p[1]))
        let result = SIMD2<Double>((Double(moved.x) - p[0]) / ego.dt, (Double(moved.y) - p[1]) / ego.dt)
        guard result[0].isFinite, result[1].isFinite else { return .zero }
        return result
    }

    func updateMotion(now: Double, dt: Double, ego: FrameMotion) {
        let centre = SIMD2<Double>(x[0], x[1])
        let relative = SIMD2<Double>(v[0], v[1]) - Self.egoVelocity(ego, at: centre)
        relativeVelocity += (relative - relativeVelocity) * min(1, dt * 10)
        let speed = (relativeVelocity[0] * relativeVelocity[0] + relativeVelocity[1] * relativeVelocity[1]).squareRoot()
        if speed > Self.movingEnter {
            isMoving = true
        } else if speed < Self.movingExit {
            isMoving = false
        }
        let t = min(max((speed - Self.movingExit) / (Self.movingFull - Self.movingExit), 0), 1)
        let target = isMoving ? max(t * t * (3 - 2 * t), 0.6) : 0
        movingAmount += (target - movingAmount) * min(1, dt * 6)
        for slot in 0..<Self.trailCapacity {
            let point = trailPoints[slot]
            trailPoints[slot] = point + Self.egoVelocity(ego, at: point) * dt
        }
        guard isMoving else {
            trailCount = 0
            return
        }
        guard now - lastTrailSample >= Self.trailInterval else { return }
        lastTrailSample = now
        trailPoints[trailHead] = SIMD2<Double>(x[0], x[1])
        trailTimes[trailHead] = now
        trailHead = (trailHead + 1) % Self.trailCapacity
        trailCount = min(trailCount + 1, Self.trailCapacity)
    }

    func trailSample(_ index: Int) -> (point: SIMD2<Double>, time: Double) {
        let slot = (trailHead - trailCount + index + Self.trailCapacity * 2) % Self.trailCapacity
        return (trailPoints[slot], trailTimes[slot])
    }

    func step(a: CGRect, b: CGRect, probe: Double, dt: Double, smoothing: Bool, params: Params) {
        let ta = SIMD4<Double>(Double(a.midX), Double(a.midY), Double(a.width), Double(a.height))
        let tb = SIMD4<Double>(Double(b.midX), Double(b.midY), Double(b.width), Double(b.height))
        let tv = (tb - ta) / probe
        guard started, smoothing, dt > 0 else {
            x = ta
            v = tv
            prevTarget = ta
            started = true
            return
        }
        let linear = prevTarget + tv * dt
        let e0 = x - prevTarget
        let ev0 = v - tv
        let current = x
        for i in 0..<4 {
            let ref = max(i % 2 == 0 ? ta[2] : ta[3], 0.004)
            let speed = abs(tv[i]) / ref
            let error = abs(current[i] - ta[i]) / ref
            var omega: Double
            if i < 2 {
                omega = params.centreBase + params.centreSpeed * speed + params.centreError * error
            } else {
                omega = params.sizeBase + params.sizeSpeed * speed + params.sizeError * error
            }
            if speed < params.parkedSpeed, error < params.parkedError { omega = min(omega, params.parkedRate) }
            if error > params.snapError { omega = max(omega, params.snapRate) }
            omega = min(omega, 120)
            let decay = exp(-omega * dt)
            let c1 = ev0[i] + omega * e0[i]
            x[i] = linear[i] + (e0[i] + c1 * dt) * decay
            v[i] = tv[i] + (ev0[i] - omega * c1 * dt) * decay
        }
        x[2] = max(x[2], 0.002)
        x[3] = max(x[3], 0.002)
        prevTarget = ta
    }

    func advance(visible: Bool, dt: Double) {
        if visible {
            appear = min(1, appear + dt / appearSeconds)
            hide = max(0, hide - dt / 0.1)
        } else {
            hide = min(1, hide + dt / 0.15)
        }
    }

    private var easeIn: Double { HUDEase.out(appear) }
    var alpha: Double { HUDEase.out(min(1, appear * 1.8)) * (1 - hide * hide) }
    var scale: Double { (1.25 - 0.25 * easeIn) * (1 + 0.06 * HUDEase.out(hide)) }
    var arm: Double { 0.35 + 0.65 * easeIn }
    var drawIn: Double {
        let k = min(max(appear, 0), 1) - 1
        let overshoot = 1.4
        return (1 + (overshoot + 1) * k * k * k + overshoot * k * k) * (1 - HUDEase.out(hide))
    }
    var tabAlpha: Double {

        HUDEase.out((appear * appearSeconds - 0.06) / 0.12) * (1 - min(1, hide / 0.6))
    }
    var tabSlide: Double { (1 - HUDEase.out((appear * appearSeconds - 0.06) / 0.12)) * 4 }
    var flash: Double { max(0, 1 - appear / 0.35) * (1 - hide) }

    struct TabText {
        var current: String
        var previous: String?
        var mix: Double
    }

    func label(key: String, text: String, now: Double) -> TabText {
        if labelKey.isEmpty {
            labelKey = key
            labelText = text
            labelUpdated = now
            return TabText(current: text, previous: nil, mix: 1)
        }
        if key != labelKey {
            labelPrevious = labelText
            labelKey = key
            labelText = text
            labelChanged = now
            labelUpdated = now
        } else if text != labelText, now - labelUpdated >= 0.2 {
            labelText = text
            labelUpdated = now
        }
        let mix = min(1, (now - labelChanged) / 0.12)
        return mix < 1 ? TabText(current: labelText, previous: labelPrevious, mix: mix) : TabText(current: labelText, previous: nil, mix: 1)
    }

    func throttled(_ slot: Int, _ text: String?, now: Double) -> String? {
        guard let text else {
            slots[slot] = nil
            return nil
        }
        if let held = slots[slot], now - held.time < 0.2 { return held.text }
        slots[slot] = (text, now)
        return text
    }
}

final class HUDAnimator {

    static let defaultLatencyMs = 40

    var params = DisplayState.Params()

    var isVisible: ((Track) -> Bool)?
    private(set) var latency = Double(HUDAnimator.defaultLatencyMs) / 1000
    private(set) var smoothing = true
    private(set) var options = HUDOptions()

    private var states: [Int: DisplayState] = [:]
    private var lockState: DisplayState?
    private var lockID = -1
    private var lastNow = 0.0
    private var frameDT = 1.0 / 60
    private var settingsRead = -10.0

    private func refreshSettings(now: Double) {
        guard now - settingsRead > 0.5 else { return }
        settingsRead = now
        let defaults = UserDefaults.standard
        smoothing = (defaults.object(forKey: SettingsKey.boxSmoothing) as? Bool) ?? true
        let ms = (defaults.object(forKey: SettingsKey.boxLatencyMs) as? Int) ?? Self.defaultLatencyMs
        latency = Double(min(max(ms, 0), 150)) / 1000
        options = HUDOptions.read()
    }

    private var appearSeconds: Double { options.style == .futuristic ? 0.34 : 0.2 }

    func update(tracks: [Track], now: Double) -> [DisplayTrack] {
        refreshSettings(now: now)
        var dt = lastNow > 0 ? now - lastNow : 1.0 / 60
        lastNow = now

        let gap = dt > 0.3
        dt = min(max(dt, 1.0 / 240), 0.1)
        frameDT = dt
        let renderTime = now - latency
        let ego = EgoMotion.shared.motion(from: now - 0.05, elapsed: 0.03)

        var out: [DisplayTrack] = []
        out.reserveCapacity(tracks.count)
        var seen = Set<Int>()
        for t in tracks {
            seen.insert(t.id)
            let s = states[t.id] ?? DisplayState()
            states[t.id] = s
            s.track = t
            if gap { s.reset() }
            s.appearSeconds = appearSeconds
            s.advance(visible: isVisible?(t) ?? true, dt: dt)
            s.step(a: t.displayRect(at: renderTime), b: t.displayRect(at: renderTime + 0.02), probe: 0.02,
                   dt: dt, smoothing: smoothing, params: params)
            s.updateMotion(now: now, dt: dt, ego: ego)
            out.append(make(t, s))
        }

        var finished: [Int] = []
        for (id, s) in states where !seen.contains(id) {
            guard let t = s.track else {
                finished.append(id)
                continue
            }
            s.advance(visible: false, dt: dt)
            if s.hide >= 1 {
                finished.append(id)
                continue
            }
            s.step(a: t.displayRect(at: renderTime), b: t.displayRect(at: renderTime + 0.02), probe: 0.02,
                   dt: dt, smoothing: smoothing, params: params)
            s.updateMotion(now: now, dt: dt, ego: ego)
            out.append(make(t, s))
        }
        for id in finished { states.removeValue(forKey: id) }
        return out
    }

    private func make(_ t: Track, _ s: DisplayState) -> DisplayTrack {
        DisplayTrack(track: t, state: s, rect: s.rect, alpha: s.alpha, scale: CGFloat(s.scale), arm: CGFloat(s.arm),
                     tabAlpha: s.tabAlpha, tabSlide: CGFloat(s.tabSlide), flash: s.flash,
                     drawIn: s.drawIn, moving: s.movingAmount)
    }

    func smoothedLockRect(_ lock: TargetLockState, now: Double) -> CGRect {
        if lockState == nil || lockID != lock.id {
            lockState = DisplayState()
            lockID = lock.id
        }
        guard let s = lockState else { return lock.predictedRect(at: now) }
        let renderTime = now - latency
        s.step(a: lock.predictedRect(at: renderTime), b: lock.predictedRect(at: renderTime + 0.02), probe: 0.02,
               dt: frameDT, smoothing: smoothing, params: params)
        return s.rect
    }

    func clearLock() {
        lockState = nil
        lockID = -1
    }
}
