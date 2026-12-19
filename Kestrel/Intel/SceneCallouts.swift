import Foundation
import CoreGraphics
import QuartzCore
import Observation

private struct SceneItem: Decodable {
    let label: String?
    let facts: [String]?
    let box: [Double]?
    let confidence: Double?

    enum CodingKeys: String, CodingKey {
        case label, facts, confidence
        case box = "box_2d"
    }
}

@Observable
@Observable
final class SceneCallouts {
    static let calloutLifetime: CFTimeInterval = 5
    private static var sceneInterval: CFTimeInterval { QuotaManager.shared.isFree ? 18 : 5 }

    private(set) var callouts: [SceneCallout] = []

    @ObservationIgnored private var busy = false
    @ObservationIgnored private var queued = false
    @ObservationIgnored private var grabID = 0
    @ObservationIgnored private var lastSceneAt: CFTimeInterval = 0

    private let requests: IntelRequestQueue

    init(requests: IntelRequestQueue) {
        self.requests = requests
    }

    func tick(requestFrame: (_ deliver: @escaping (CGImage?) -> Void) -> Void) {
        guard Settings.intelEnabled, Settings.sceneCalloutsEnabled, !busy, requests.isOnline else { return }
        let now = CACurrentMediaTime()
        guard now - lastSceneAt >= Self.sceneInterval, !requests.usableRoutes(kind: .scene, now: now).isEmpty,
              now >= requests.netBlockedUntil else { return }

        lastSceneAt = now
        busy = true
        grabID += 1
        let currentGrab = grabID
        requestFrame { [weak self] image in
            DispatchQueue.main.async { self?.frameArrived(image, grabID: currentGrab) }
        }
    }

    func releaseStale(now: CFTimeInterval) {
        if busy, !queued, now - lastSceneAt > 2 { busy = false }
    }

    func expire(now: CFTimeInterval) {
        if callouts.contains(where: { $0.expires <= now }) {
            callouts = callouts.filter { $0.expires > now }
        }
    }

    private func frameArrived(_ image: CGImage?, grabID: Int) {
        guard grabID == self.grabID, busy, !queued else { return }
        guard let image else {
            busy = false
            lastSceneAt = CACurrentMediaTime() - Self.sceneInterval + 0.5
            return
        }
        queued = true
        let routes = requests.usableRoutes(kind: .scene)
        let media = IntelRequestQueue.mediaResolution(GeminiClient.lowRes)
        let reset: () -> Void = { [weak self] in
            self?.busy = false
            self?.queued = false
        }
        guard !routes.isEmpty else {
            reset()
            return
        }
        requests.enqueue(IntelJob(kind: .scene, routes: routes, ttl: 10, isStale: { !Settings.sceneCalloutsEnabled || !Settings.intelEnabled }, onStale: reset, work: { [weak self] route in
            let items = try await SceneCallouts.queryScene(route: route, frame: image, media: media)
            await MainActor.run { self?.apply(items) }
        }, onFail: reset))
    }

    private func apply(_ items: [SceneItem]) {
        busy = false
        queued = false
        let now = CACurrentMediaTime()
        var result: [SceneCallout] = []
        for item in items.prefix(4) {
            guard let label = item.label, !label.isEmpty, let box = item.box, box.count == 4 else { continue }
            let ymin = min(max(box[0], 0), 1000) / 1000
            let xmin = min(max(box[1], 0), 1000) / 1000
            let ymax = min(max(box[2], 0), 1000) / 1000
            let xmax = min(max(box[3], 0), 1000) / 1000
            guard xmax > xmin, ymax > ymin else { continue }
            result.append(SceneCallout(
                label: DisplayText.plain(label),
                facts: Array((item.facts ?? []).prefix(2)).map { DisplayText.sentence($0) },
                rect: CGRect(x: xmin, y: ymin, width: xmax - xmin, height: ymax - ymin),
                created: now,
                expires: now + Self.calloutLifetime,
                confidence: min(max(item.confidence ?? 0, 0), 1)
            ))
        }
        callouts = result
    }

    private static func queryScene(route: VisionRoute, frame: CGImage, media: String?) async throws -> [SceneItem] {
        guard let jpeg = GeminiClient.jpeg(from: frame, maxDimension: 768, quality: 0.7) else { throw VisionError.decoding }

        let prompt = """
        You are the scene analysis module of a camera app. Pick up to 4 distinct, interesting things in this image that are NOT vehicles and NOT people: trees, sky or sun, buildings, signs, street furniture, animals.
        For each give: label as a short plain name in 1 to 3 words (for example "Deciduous tree", "Brick building", "Street lamp"), exactly 2 short facts (at most 28 characters each), and box_2d as [ymin, xmin, ymax, xmax] on a 0 to 1000 scale, and confidence from 0 to 1 for how sure you are of the label. Skip anything you are not sure about.
        Never read licence plates or identify people.
        """
        let item = Schema.object([
            ("label", Schema.string()),
            ("facts", Schema.array(of: Schema.string())),
            ("box_2d", Schema.array(of: Schema.integer())),
            ("confidence", Schema.number("0 to 1")),
        ])
        let request = VisionRequest(prompt: prompt, jpegs: [jpeg], schema: Schema.array(of: item), maxOutputTokens: 700, mediaResolution: media)
        return try await route.send(request).decode([SceneItem].self)
    }
}
