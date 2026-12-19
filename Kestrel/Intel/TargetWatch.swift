import Foundation
import CoreGraphics
import Observation

private struct TargetGuess: Decodable {
    let label: String?
    let detail: String?
    let confidence: Double?
}

@MainActor
@Observable
final class TargetWatch {
    private(set) var target: IntelTarget?
    private(set) var lockedTrackID: String?
    private(set) var targetIdents: [Int: TargetIdent] = [:]

    @ObservationIgnored weak var lockDriver: TargetLockDriving?
    @ObservationIgnored var vehicleDisplay: (String) -> String? = { _ in nil }
    @ObservationIgnored private var watchHits: [String: IntelTarget] = [:]
    @ObservationIgnored private var lastWatchHit: String?
    @ObservationIgnored private var identifiedLocks: Set<Int> = []

    private let requests: IntelRequestQueue

    init(requests: IntelRequestQueue) {
        self.requests = requests
    }

    func lock(trackID: String) {
        lockedTrackID = trackID
        refreshTarget()
        lockDriver?.lockTrack(displayID: trackID, watchLabel: nil)
    }

    func unlock() {
        let had = lockedTrackID != nil
        lockedTrackID = nil
        refreshTarget()
        if had { lockDriver?.unlockTarget() }
    }

    func toggleLock(trackID: String) {
        if lockedTrackID == trackID { unlock() } else { lock(trackID: trackID) }
    }

    func isLocked(_ trackID: String) -> Bool { lockedTrackID == trackID }

    func isWatched(_ trackID: String) -> Bool { watchHits[trackID] != nil }

    @discardableResult
    func identifyTarget(lockID: Int, crop: CGImage) -> Bool {
        guard Settings.intelEnabled, requests.isOnline, !identifiedLocks.contains(lockID) else { return false }
        let routes = requests.usableRoutes(kind: .locked)
        guard !routes.isEmpty else { return false }
        identifiedLocks.insert(lockID)

        let media = IntelRequestQueue.mediaResolution(GeminiClient.mediumRes)
        requests.enqueue(IntelJob(kind: .locked, routes: routes, ttl: 40, work: { [weak self] route in
            let guess = try await TargetWatch.queryTarget(route: route, crop: crop, media: media)
            await MainActor.run { self?.applyTargetGuess(lockID: lockID, guess: guess) }
        }, onFail: { [weak self] in
            self?.identifiedLocks.remove(lockID)
        }))
        return true
    }

    private func applyTargetGuess(lockID: Int, guess: TargetGuess) {
        let label = IntelText.clean(guess.label).uppercased()
        guard !label.isEmpty else { return }
        targetIdents[lockID] = TargetIdent(
            label: label,
            detail: IntelText.clean(guess.detail).uppercased(),
            confidence: min(max(guess.confidence ?? 0, 0), 1)
        )
        if targetIdents.count > 8, let oldest = targetIdents.keys.min() { targetIdents[oldest] = nil }
    }

    func trackEnded(_ trackID: String) {
        watchHits[trackID] = nil
        if lockedTrackID == trackID { lockedTrackID = nil }
        refreshTarget()
    }

    func recordWatchMatch(trackID: String, item: WatchItem) {
        watchHits[trackID] = IntelTarget(
            trackID: trackID,
            label: item.label.isEmpty ? "WATCHLIST" : item.label.uppercased(),
            description: item.description,
            manual: false
        )
        lastWatchHit = trackID

        if let driver = lockDriver, !driver.hasActiveLock {
            driver.lockTrack(displayID: trackID, watchLabel: watchHits[trackID]?.label)
        }
    }

    func clearWatchMatch(trackID: String) {
        watchHits[trackID] = nil
    }

    func refreshTarget() {
        let next: IntelTarget?
        if let locked = lockedTrackID {
            next = IntelTarget(trackID: locked, label: "MANUAL LOCK", description: vehicleDisplay(locked) ?? "ID PENDING", manual: true)
        } else if let id = lastWatchHit, let hit = watchHits[id] {
            next = hit
        } else {
            next = watchHits.values.first
        }
        if next != target { target = next }
    }

    private static func queryTarget(route: VisionRoute, crop: CGImage, media: String?) async throws -> TargetGuess {
        guard let jpeg = GeminiClient.jpeg(from: crop, maxDimension: 384, quality: 0.7) else { throw VisionError.decoding }

        let prompt = """
        Identify the single main object in this image, which a camera app has locked onto. It may be street furniture, a sign, a pole, a building part, a tree, a vehicle, an animal or anything else.
        label is a short name in 1 to 3 words, for example "street lamp", "bus shelter", "stop sign", "parked van".
        detail is at most 3 words about type or material, for example "cast iron", "red brick", "white, high roof".
        Never read licence plates or identify people. If the image is too small, blurry or unclear, leave label empty and use confidence 0. confidence is between 0 and 1.
        """
        let schema = Schema.object([
            ("label", Schema.string()),
            ("detail", Schema.string()),
            ("confidence", Schema.number("0 to 1")),
        ])
        let request = VisionRequest(prompt: prompt, jpegs: [jpeg], schema: schema, maxOutputTokens: 200, mediaResolution: media)
        return try await route.send(request).decode(TargetGuess.self)
    }
}
