import Foundation
import QuartzCore

@MainActor
final class IntelRequestQueue {
    private static let minRequestGap: CFTimeInterval = 0.34
    private static let maxInFlight = 2
    private static let maxAttempts = 3

    let quota: QuotaManager
    var isOnline = true
    var netBlockedUntil: CFTimeInterval = 0
    var onOutcome: (() -> Void)?

    private var queue: [IntelJob] = []
    private var inFlight = 0
    private var lastStart: CFTimeInterval = 0
    private var pumpScheduled = false
    private var lastErrors: [VisionProviderID: String] = [:]

    init(quota: QuotaManager) {
        self.quota = quota
    }

    static func mediaResolution(_ level: String) -> String? { Settings.apiTier == .free ? level : nil }

    func enqueue(_ job: IntelJob) {
        insert(job, front: false)
        let cap = quota.isFree ? 8 : 40
        while queue.count > cap, let last = queue.popLast() { last.onStale() }
        pump()
    }

    private func insert(_ job: IntelJob, front: Bool) {
        let index = queue.firstIndex(where: { front ? $0.kind >= job.kind : $0.kind > job.kind }) ?? queue.count
        queue.insert(job, at: index)
    }

    func usableRoutes(kind: IntelKind, strong: Bool = false, now: CFTimeInterval = CACurrentMediaTime()) -> [VisionRoute] {
        VisionRouting.routes(strong: strong).filter {
            !$0.key.isEmpty && !quota.isBlocked($0.quotaKey, now: now) && quota.policyAllows(kind, model: $0.quotaKey)
        }
    }

    private func choose(for job: IntelJob, now: CFTimeInterval) -> (route: VisionRoute?, wait: TimeInterval?) {
        var wait: TimeInterval?
        for route in job.routes {
            switch quota.admit(model: route.quotaKey, kind: job.kind, now: now) {
            case .go:
                return (route, nil)
            case .deny:
                continue
            case .wait(let seconds):
                wait = min(wait ?? seconds, seconds)
                if !quota.isBlocked(route.quotaKey, now: now) { return (nil, wait) }
            }
        }
        return (nil, wait)
    }

    func pump() {
        let now = CACurrentMediaTime()
        var i = 0
        while i < queue.count {
            let job = queue[i]
            if job.expires <= now || job.isStale() {
                queue.remove(at: i)
                job.onStale()
            } else {
                i += 1
            }
        }
        guard !queue.isEmpty, inFlight < Self.maxInFlight else { return }

        var wait: TimeInterval?
        if now < netBlockedUntil {
            wait = netBlockedUntil - now
        } else if now < lastStart + Self.minRequestGap {
            wait = lastStart + Self.minRequestGap - now
        } else {
            var index = 0
            while index < queue.count {
                let job = queue[index]
                let choice = choose(for: job, now: now)
                if let route = choice.route {
                    queue.remove(at: index)
                    start(job, route: route, now: now)
                    pump()
                    return
                } else if let seconds = choice.wait {
                    wait = min(wait ?? seconds, seconds)
                    index += 1
                } else {
                    queue.remove(at: index)
                    job.onStale()
                }
            }
        }

        if let wait, !pumpScheduled {
            pumpScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + min(max(wait, 0.05), 2)) { [weak self] in
                self?.pumpScheduled = false
                self?.pump()
            }
        }
    }

    private func start(_ job: IntelJob, route: VisionRoute, now: CFTimeInterval) {
        inFlight += 1
        lastStart = now
        quota.started(model: route.quotaKey)
        Task { [weak self] in
            do {
                try await job.work(route)
                await MainActor.run { self?.jobSucceeded(job, route: route) }
            } catch {
                await MainActor.run { self?.jobFailed(job, route: route, error: error) }
            }
        }
    }

    private func jobSucceeded(_ job: IntelJob, route: VisionRoute) {
        inFlight -= 1
        quota.finished(model: route.quotaKey)
        quota.succeeded(model: route.quotaKey)
        lastErrors[route.provider] = nil
        onOutcome?()
        pump()
    }

    private func jobFailed(_ job: IntelJob, route: VisionRoute, error: Error) {
        inFlight -= 1
        quota.finished(model: route.quotaKey)
        let now = CACurrentMediaTime()
        let name = route.provider.displayName
        let hasBackup = job.routes.contains { $0.quotaKey != route.quotaKey }
        var retry = false

        if let failure = error as? VisionError {
            switch failure {
            case .rateLimited(let retryAfter):
                quota.rateLimited(model: route.quotaKey, retryDelay: retryAfter, daily: false, now: now)
                lastErrors[route.provider] = "\(name) rate limited"
                retry = true
            case .dailyQuota:
                quota.rateLimited(model: route.quotaKey, retryDelay: nil, daily: true, now: now)
                lastErrors[route.provider] = nil
                retry = hasBackup
            case .verifyRequired:
                quota.needsVerification(now: now)
                lastErrors[route.provider] = nil
                retry = true
            case .server:
                quota.backOff(model: route.quotaKey, now: now)
                lastErrors[route.provider] = "\(name) unavailable"
                retry = true
            case .offline:
                netBlockedUntil = now + 3
                lastErrors[route.provider] = "Offline"
                retry = true
            case .timeout:
                lastErrors[route.provider] = "\(name) unavailable"
                retry = true
            case .noKey:
                lastErrors[route.provider] = route.provider.missingKeyText
                retry = hasBackup
            case .badKey:
                lastErrors[route.provider] = "\(name) key rejected"
                if hasBackup { quota.block(model: route.quotaKey, for: 60, now: now) }
                retry = hasBackup
            case .noCredits:
                lastErrors[route.provider] = "\(name) needs credits"
                if hasBackup { quota.block(model: route.quotaKey, for: 300, now: now) }
                retry = hasBackup
            case .formatError:
                lastErrors[route.provider] = "\(name) request format error"
                if hasBackup { quota.block(model: route.quotaKey, for: 60, now: now) }
                retry = hasBackup
            default:
                lastErrors[route.provider] = "\(name) error"
            }
        } else {
            lastErrors[route.provider] = "\(name) error"
        }

        if retry, job.attempts + 1 < Self.maxAttempts {
            var again = job
            again.attempts += 1
            insert(again, front: true)
        } else {
            job.onFail()
        }
        onOutcome?()
        pump()
    }

    func clearRecoveredErrors(now: CFTimeInterval) {
        guard !lastErrors.isEmpty, inFlight == 0, queue.isEmpty, now - lastStart > 10 else { return }
        for (provider, _) in lastErrors {
            let route = provider == .gemini ? VisionRouting.gemini() : VisionRouting.openRouter()
            if !quota.isBlocked(route.quotaKey, now: now) { lastErrors[provider] = nil }
        }
    }

    func issue(for route: VisionRoute, now: CFTimeInterval) -> String? {
        let name = route.provider.displayName
        if route.key.isEmpty { return route.provider.missingKeyText }
        if !isOnline { return "Offline" }
        if route.provider == .gemini, quota.verifyRequired { return "Verify your account in AI Studio" }
        if quota.isExhausted(route.quotaKey) { return "\(name) limit reached, resets at \(quota.resetTime(for: route.quotaKey))" }
        if quota.blockedUntil(route.quotaKey) > now, lastErrors[route.provider] == "\(name) rate limited" { return "\(name) rate limited" }
        return lastErrors[route.provider]
    }
}
