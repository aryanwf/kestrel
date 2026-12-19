import Foundation
import Observation
import CoreGraphics
import QuartzCore
import Network

@MainActor
@Observable
final class IntelService {
    private(set) var intelIssue: String? = "No Gemini API key"
    private(set) var quotaBadge = ""
    private(set) var quotaFraction = 1.0

    let quota: QuotaManager
    let requests: IntelRequestQueue
    let watch: TargetWatch
    let vehicleID: VehicleIdentifier
    let scene: SceneCallouts
    let hostVehicle: HostVehicleIdentifier

    var vehicles: [String: VehicleIntel] { vehicleID.vehicles }
    var target: IntelTarget? { watch.target }
    var lockedTrackID: String? { watch.lockedTrackID }
    var targetIdents: [Int: TargetIdent] { watch.targetIdents }
    var callouts: [SceneCallout] { scene.callouts }
    var host: HostVehicleState { hostVehicle.host }

    var lockDriver: TargetLockDriving? {
        get { watch.lockDriver }
        set { watch.lockDriver = newValue }
    }

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored nonisolated(unsafe) private var timer: Timer?

    init(quota: QuotaManager = .shared) {
        self.quota = quota
        let requests = IntelRequestQueue(quota: quota)
        let watch = TargetWatch(requests: requests)
        let vehicleID = VehicleIdentifier(requests: requests, watch: watch)
        self.requests = requests
        self.watch = watch
        self.vehicleID = vehicleID
        scene = SceneCallouts(requests: requests)
        hostVehicle = HostVehicleIdentifier(requests: requests)
        watch.vehicleDisplay = { [weak vehicleID] trackID in vehicleID?.vehicles[trackID]?.display }
        requests.onOutcome = { [weak self] in self?.refreshStatus() }

        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.requests.isOnline = path.status == .satisfied
                self?.refreshStatus()
            }
        }
        monitor.start(queue: DispatchQueue(label: "kestrel.intel.net"))
        DispatchQueue.main.async { [weak self] in
            self?.refreshStatus()
            self?.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.tick()
            }
        }
    }

    deinit {
        monitor.cancel()
        timer?.invalidate()
    }

    func lock(trackID: String) { watch.lock(trackID: trackID) }

    func unlock() { watch.unlock() }

    func toggleLock(trackID: String) { watch.toggleLock(trackID: trackID) }

    @discardableResult
    func identifyTarget(lockID: Int, crop: CGImage) -> Bool {
        watch.identifyTarget(lockID: lockID, crop: crop)
    }

    func updateVehicle(trackID: String, gallery: GallerySnapshot, colour: String?) {
        vehicleID.update(trackID: trackID, gallery: gallery, colour: colour)
    }

    func trackEnded(_ trackID: String) {
        vehicleID.finish(trackID)
        watch.trackEnded(trackID)
    }

    func sceneTick(requestFrame: (_ deliver: @escaping SceneFrameDelivery) -> Void) {
        scene.tick(requestFrame: requestFrame)
    }

    func hostTick(requestFrame: (_ deliver: @escaping SceneFrameDelivery) -> Void) {
        hostVehicle.tick(requestFrame: requestFrame)
    }

    private func tick() {
        let now = CACurrentMediaTime()
        scene.releaseStale(now: now)
        hostVehicle.releaseStale(now: now)
        scene.expire(now: now)
        vehicleID.reconsider()
        requests.clearRecoveredErrors(now: now)
        requests.pump()
        refreshStatus()
    }

    private func refreshStatus() {
        let now = CACurrentMediaTime()
        let routes = VisionRouting.routes()
        let issue: String?
        if !Settings.intelEnabled {
            issue = nil
        } else if let primary = routes.first, let problem = requests.issue(for: primary, now: now) {
            if problem == "Offline" {
                issue = problem
            } else if routes.count > 1, let backup = requests.issue(for: routes[1], now: now) {
                issue = "\(problem); \(backup)"
            } else if routes.count > 1 {
                issue = "\(problem), using \(routes[1].provider.displayName)"
            } else {
                issue = problem
            }
        } else {
            issue = nil
        }
        if issue != intelIssue { intelIssue = issue }

        var models = [routes[0].quotaKey]
        if Settings.aiProvider == .gemini, Settings.escalationEnabled { models.append(Settings.effectiveEscalationModel) }
        let badge = quota.badge(models: models)
        let text = badge?.text ?? ""
        let fraction = badge?.fraction ?? 1
        if text != quotaBadge { quotaBadge = text }
        if fraction != quotaFraction { quotaFraction = fraction }
    }
}
