import Foundation
import Observation
import QuartzCore

enum IntelKind: Int, Comparable {
    case locked = 0
    case watch
    case firstPass
    case escalation
    case scene
    case host

    static func < (a: IntelKind, b: IntelKind) -> Bool { a.rawValue < b.rawValue }

    var reserved: Bool { rawValue <= IntelKind.watch.rawValue }
}

struct DayUsage: Codable, Equatable {
    var day = ""
    var calls = 0
    var prompt = 0
    var candidates = 0
    var thoughts = 0

    var exhausted = false

    var tokens: Int { prompt + candidates + thoughts }
}

enum Admission {
    case go
    case wait(TimeInterval)
    case deny
}

@MainActor
@Observable
final class QuotaManager {
    static let shared = QuotaManager()
    nonisolated static let pacific = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600)!

    nonisolated static let openRouterFreeKey = "or:free"

    nonisolated static func openRouterKey(for model: String) -> String {
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return id.hasSuffix(":free") ? openRouterFreeKey : "or:" + id
    }

    nonisolated static func isOpenRouter(_ key: String) -> Bool { key.hasPrefix("or:") }

    nonisolated static let rpmShare = 0.7

    nonisolated static let reserve = 0.2
    nonisolated static let firstPassPerMinute = 8

    private(set) var revision = 0
    @ObservationIgnored private(set) var verifyRequired = false

    private struct Runtime {
        var tokens = 1.0
        var lastRefill: CFTimeInterval = 0
        var inFlight = 0
        var blockedUntil: CFTimeInterval = 0
        var step = 0
        var tokenLog: [(CFTimeInterval, Int)] = []
    }

    @ObservationIgnored private var usage: [String: DayUsage] = [:]
    @ObservationIgnored private var runtime: [String: Runtime] = [:]
    @ObservationIgnored private var verifyUntil: CFTimeInterval = 0
    @ObservationIgnored private var firstPassTimes: [CFTimeInterval] = []
    @ObservationIgnored private var nextRoll = Date.distantPast

    private init() {
        if let text = SettingsStore.standard.storedValue(SettingsKey.quotaUsage), let data = text.data(using: .utf8),
           let saved = try? JSONDecoder().decode([String: DayUsage].self, from: data) {
            usage = saved
        }
        roll()
    }

    private nonisolated static func calendar(utc: Bool) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc ? (TimeZone(secondsFromGMT: 0) ?? pacific) : pacific
        return cal
    }

    nonisolated static func dayKey(_ date: Date = Date(), utc: Bool = false) -> String {
        let c = calendar(utc: utc).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    nonisolated static func nextReset(after date: Date = Date(), utc: Bool = false) -> Date {
        let cal = calendar(utc: utc)
        let start = cal.startOfDay(for: date)
        return cal.date(byAdding: .day, value: 1, to: start) ?? date.addingTimeInterval(3600)
    }

    var resetDate: Date { Self.nextReset() }

    func resetTime(for model: String?) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: Self.nextReset(utc: model.map { Self.isOpenRouter($0) } ?? false))
    }

    var resetText: String { resetTime(for: nil) }

    private func roll() {
        let now = Date()
        guard now >= nextRoll else { return }
        nextRoll = min(Self.nextReset(after: now), Self.nextReset(after: now, utc: true))
        var changed = false
        for (model, u) in usage {
            let key = Self.dayKey(now, utc: Self.isOpenRouter(model))
            if u.day != key {
                usage[model] = DayUsage(day: key)
                changed = true
            }
        }
        if changed { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(usage), let text = String(data: data, encoding: .utf8) {
            SettingsStore.standard[SettingsKey.quotaUsage] = text
        }
        revision &+= 1
    }

    func limited(_ model: String) -> Bool {
        if Self.isOpenRouter(model) { return model == Self.openRouterFreeKey }
        return Settings.apiTier == .free
    }

    var isFree: Bool { limited(VisionRouting.primary().quotaKey) }

    func today(_ model: String) -> DayUsage {
        roll()
        return usage[model] ?? DayUsage(day: Self.dayKey(utc: Self.isOpenRouter(model)))
    }

    private func mutate(_ model: String, _ change: (inout DayUsage) -> Void) {
        roll()
        var u = usage[model] ?? DayUsage(day: Self.dayKey(utc: Self.isOpenRouter(model)))
        change(&u)
        usage[model] = u
        save()
    }

    func remaining(_ model: String) -> Int? {
        guard limited(model) else { return nil }
        return max(0, Settings.limits(for: model).rpd - today(model).calls)
    }

    func fraction(_ model: String) -> Double? {
        guard limited(model) else { return nil }
        let rpd = max(1, Settings.limits(for: model).rpd)
        return min(1, max(0, Double(rpd - today(model).calls) / Double(rpd)))
    }

    func isExhausted(_ model: String) -> Bool {
        if today(model).exhausted { return true }
        return limited(model) && remaining(model) == 0
    }

    func blockedUntil(_ model: String) -> CFTimeInterval {
        runtime[model]?.blockedUntil ?? 0
    }

    func isBlocked(_ model: String, now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        blockedUntil(model) > now || isExhausted(model) || (!Self.isOpenRouter(model) && verifyRequired && verifyUntil > now)
    }

    func isThrottled(_ model: String, now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        if isBlocked(model, now: now) { return true }
        guard limited(model) else { return false }
        return (fraction(model) ?? 1) < Self.reserve
    }

    func policyAllows(_ kind: IntelKind, model: String) -> Bool {
        if isExhausted(model) { return false }
        guard limited(model), let f = fraction(model) else { return true }
        switch kind {
        case .locked, .watch: return true
        case .firstPass: return f >= Self.reserve
        case .escalation: return f >= 0.30
        case .scene: return f >= 0.40
        case .host: return f >= 0.50
        }
    }

    func firstPassAvailable(now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        guard isFree else { return true }
        firstPassTimes.removeAll { now - $0 > 60 }
        return firstPassTimes.count < Self.firstPassPerMinute
    }

    func noteFirstPass(now: CFTimeInterval = CACurrentMediaTime()) {
        if isFree { firstPassTimes.append(now) }
    }

    func admit(model: String, kind: IntelKind, now: CFTimeInterval = CACurrentMediaTime()) -> Admission {
        if isExhausted(model) { return .deny }
        if !policyAllows(kind, model: model) { return .deny }
        if !Self.isOpenRouter(model), verifyRequired, verifyUntil > now { return .wait(verifyUntil - now) }

        var r = runtime[model] ?? Runtime()
        defer { runtime[model] = r }
        if r.blockedUntil > now { return .wait(r.blockedUntil - now) }
        guard limited(model) else { return .go }

        if r.inFlight >= 1 { return .wait(0.25) }
        let limits = Settings.limits(for: model)
        let rate = Self.rpmShare * Double(limits.rpm) / 60
        if r.lastRefill == 0 { r.lastRefill = now }
        r.tokens = min(1, r.tokens + (now - r.lastRefill) * rate)
        r.lastRefill = now
        if r.tokens < 1 { return .wait(max(0.1, (1 - r.tokens) / max(rate, 0.001))) }

        if limits.tpm > 0 {
            r.tokenLog.removeAll { now - $0.0 > 60 }
            let used = r.tokenLog.reduce(0) { $0 + $1.1 }
            if Double(used + 1500) > Self.rpmShare * Double(limits.tpm) { return .wait(2) }
        }
        return .go
    }

    func started(model: String, now: CFTimeInterval = CACurrentMediaTime()) {
        var r = runtime[model] ?? Runtime()
        r.inFlight += 1
        if limited(model) { r.tokens = max(0, r.tokens - 1) }
        runtime[model] = r
        mutate(model) { $0.calls += 1 }
    }

    func finished(model: String) {
        guard var r = runtime[model] else { return }
        r.inFlight = max(0, r.inFlight - 1)
        runtime[model] = r
    }

    func succeeded(model: String) {
        runtime[model]?.step = 0
        if !Self.isOpenRouter(model), verifyRequired {
            verifyRequired = false
            revision &+= 1
        }
    }

    func recordUsage(model: String, usage u: VisionUsage) {
        DispatchQueue.main.async {
            let now = CACurrentMediaTime()
            self.mutate(model) {
                $0.prompt += u.prompt
                $0.candidates += u.candidates
                $0.thoughts += u.thoughts
            }
            var r = self.runtime[model] ?? Runtime()
            r.tokenLog.append((now, u.prompt + u.candidates + u.thoughts))
            r.tokenLog.removeAll { now - $0.0 > 60 }
            self.runtime[model] = r
        }
    }

    @discardableResult
    func rateLimited(model: String, retryDelay: Double?, daily: Bool, now: CFTimeInterval = CACurrentMediaTime()) -> TimeInterval {
        if daily {
            mutate(model) { $0.exhausted = true }
            return 0
        }
        var r = runtime[model] ?? Runtime()
        r.step += 1
        let delay: TimeInterval
        if let retryDelay, retryDelay > 0 {
            delay = min(600, retryDelay + 0.5)
        } else {
            delay = min(60, 5 * pow(2, Double(r.step - 1))) * Double.random(in: 1...1.25)
        }
        r.blockedUntil = now + delay
        r.tokens = 0
        runtime[model] = r
        revision &+= 1
        return delay
    }

    func backOff(model: String, now: CFTimeInterval = CACurrentMediaTime()) {
        var r = runtime[model] ?? Runtime()
        r.step += 1
        r.blockedUntil = now + min(60, 2 * pow(2, Double(r.step - 1))) * Double.random(in: 1...1.25)
        runtime[model] = r
    }

    func needsVerification(now: CFTimeInterval = CACurrentMediaTime()) {
        verifyRequired = true
        verifyUntil = now + 60
        revision &+= 1
    }

    func block(model: String, for seconds: TimeInterval, now: CFTimeInterval = CACurrentMediaTime()) {
        var r = runtime[model] ?? Runtime()
        r.blockedUntil = max(r.blockedUntil, now + seconds)
        runtime[model] = r
        revision &+= 1
    }

    func resetToday() {
        usage = [:]
        runtime = [:]
        verifyRequired = false
        save()
    }

    func badge(models: [String]) -> (text: String, fraction: Double)? {
        var worst: (String, Double)?
        for model in models where limited(model) {
            let f = fraction(model) ?? 1
            if worst == nil || f < worst!.1 { worst = (model, f) }
        }
        guard let (model, f) = worst else { return nil }
        return ("FREE \(today(model).calls)/\(Settings.limits(for: model).rpd)", f)
    }
}
