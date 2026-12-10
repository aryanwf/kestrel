import SwiftUI
import QuartzCore

extension SettingsKey {
    /// Ease boxes toward the tracker instead of drawing it directly (debug switch; default on).
    static let boxSmoothing = "boxSmoothing"
    /// How far behind "now" boxes are drawn, in milliseconds: the camera preview shows frames a little late.
    static let boxLatencyMs = "boxLatencyMs"
}

enum HUDEase {
    /// Cubic ease-out, 0...1.
    static func out(_ x: Double) -> Double {
        let k = 1 - min(max(x, 0), 1)
        return 1 - k * k * k
    }
}

/// What the overlay draws for one track on one display frame.
struct DisplayTrack {
    let track: Track
    let state: DisplayState
    /// Smoothed rect, normalized frame coordinates, top-left origin.
    let rect: CGRect
    /// Opacity of the whole box from the appear / disappear transitions.
    let alpha: Double
    /// Bracket scale about the centre: 1.25 settling to 1 on appear, 1 growing to 1.06 on disappear.
    let scale: CGFloat
    /// Fraction of the full bracket arm length that is drawn (corners draw in).
    let arm: CGFloat
    let tabAlpha: Double
    /// Pixels the label tab still has to slide.
    let tabSlide: CGFloat
    /// Faint outline flash right after the box appears, 0...1.
    let flash: Double
}

/// Per-id display state: critically damped spring on the box (centre and size), appear / disappear progress,
/// and label crossfade / rate limiting. Main thread only.
final class DisplayState {
    /// Spring tuning, picked with a noisy-detector simulation (30/45/60 Hz detections drawn at 120 Hz). The spring
    /// rate is `base + speed * (box sizes/s) + error * (box sizes)` in rad/s: stiff only while the box is really
    /// moving or far off, soft (steady) at rest.
    struct Params {
        var centreBase = 5.0
        var centreSpeed = 14.0
        var centreError = 15.0
        var sizeBase = 4.0
        var sizeSpeed = 6.0
        var sizeError = 6.0
        /// Error (in box sizes) above which the box eases quickly to the target instead of gliding.
        var snapError = 1.2
        var snapRate = 40.0
    }

    var track: Track?
    private var x = SIMD4<Double>(repeating: 0)
    private var v = SIMD4<Double>(repeating: 0)
    private var prevTarget = SIMD4<Double>(repeating: 0)
    private var started = false

    /// 0...1 over 0.2 s while visible.
    private(set) var appear = 0.0
    /// 0...1 over 0.15 s while hidden.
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

    func reset() { started = false }

    /// Moves the spring toward the target rect `a` (and `b`, the same target `probe` seconds later, which gives its
    /// velocity including camera motion). The target is a sawtooth: it jumps at every detector update, and the spring
    /// is what turns that into a continuous path.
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
            appear = min(1, appear + dt / 0.2)
            hide = max(0, hide - dt / 0.1)
        } else {
            hide = min(1, hide + dt / 0.15)
        }
    }

    // MARK: Transition curves

    private var easeIn: Double { HUDEase.out(appear) }
    var alpha: Double { HUDEase.out(min(1, appear * 1.8)) * (1 - hide * hide) }
    var scale: Double { (1.25 - 0.25 * easeIn) * (1 + 0.06 * HUDEase.out(hide)) }
    var arm: Double { 0.35 + 0.65 * easeIn }
    var tabAlpha: Double {
        // The tab follows the brackets by 60 ms and leaves first on the way out.
        HUDEase.out((appear * 0.2 - 0.06) / 0.12) * (1 - min(1, hide / 0.6))
    }
    var tabSlide: Double { (1 - HUDEase.out((appear * 0.2 - 0.06) / 0.12)) * 4 }
    var flash: Double { max(0, 1 - appear / 0.35) * (1 - hide) }

    // MARK: Text

    struct TabText {
        var current: String
        var previous: String?
        var mix: Double
    }

    /// Label text for the tab. A different `key` (class, id, colour, status) crossfades over 120 ms; a change in
    /// the text alone (the confidence digits) is accepted at most 5 times a second, without a fade.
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

    /// Readout text that changes every detection (range, closing speed), updated at most 5 times a second.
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

/// Owns the display state of every track and of the target lock, so `OverlayLayer` only draws what it is given.
/// Call `update` once per display frame. Main thread only.
///
/// Time: boxes are drawn for the camera content that the preview layer is showing, `latency` seconds before the
/// frame's display time, not extrapolated to "now". Everything is keyed to capture and display timestamps, never to
/// the time a snapshot happened to arrive on the main thread.
final class HUDAnimator {
    /// Seconds between a frame being captured and the preview showing it, roughly one to two frames. Tunable at
    /// Settings > TRACKING > BOX LATENCY.
    static let defaultLatencyMs = 40

    var params = DisplayState.Params()
    /// Decides whether a track is shown at all (set by the strict display mode). Hidden tracks play the disappear
    /// transition; tracks that return before it ends reappear from where they are.
    var isVisible: ((Track) -> Bool)?
    private(set) var latency = Double(HUDAnimator.defaultLatencyMs) / 1000
    private(set) var smoothing = true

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
    }

    func update(tracks: [Track], now: Double) -> [DisplayTrack] {
        refreshSettings(now: now)
        var dt = lastNow > 0 ? now - lastNow : 1.0 / 60
        lastNow = now
        // A long gap (app was in the background): start over rather than spring across the screen.
        let gap = dt > 0.3
        dt = min(max(dt, 1.0 / 240), 0.1)
        frameDT = dt
        let renderTime = now - latency

        var out: [DisplayTrack] = []
        out.reserveCapacity(tracks.count)
        var seen = Set<Int>()
        for t in tracks {
            seen.insert(t.id)
            let s = states[t.id] ?? DisplayState()
            states[t.id] = s
            s.track = t
            if gap { s.reset() }
            s.advance(visible: isVisible?(t) ?? true, dt: dt)
            s.step(a: t.displayRect(at: renderTime), b: t.displayRect(at: renderTime + 0.02), probe: 0.02,
                   dt: dt, smoothing: smoothing, params: params)
            out.append(make(t, s))
        }

        // Tracks that left the list play the disappear transition from where they were.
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
            out.append(make(t, s))
        }
        for id in finished { states.removeValue(forKey: id) }
        return out
    }

    private func make(_ t: Track, _ s: DisplayState) -> DisplayTrack {
        DisplayTrack(track: t, state: s, rect: s.rect, alpha: s.alpha, scale: CGFloat(s.scale), arm: CGFloat(s.arm),
                     tabAlpha: s.tabAlpha, tabSlide: CGFloat(s.tabSlide), flash: s.flash)
    }

    // MARK: Target lock

    /// Smoothed rect for the lock box. Same spring as the tracks, so lock and track boxes move alike.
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
