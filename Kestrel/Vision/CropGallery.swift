import Foundation
import CoreImage
import CoreVideo
import CoreGraphics
import Vision

/// One saved view of a vehicle, cut from the full-resolution camera buffer.
struct GalleryShot: Identifiable {
    let id: Int
    /// CACurrentMediaTime clock.
    let time: Double
    /// Normalized rect (top-left origin) in the frame it was taken from.
    let rect: CGRect
    let aspect: CGFloat
    /// 0 front or rear (narrow), 1 three-quarter, 2 side (wide).
    let bucket: Int
    let score: Float
    let sharpness: Float
    /// At most 640 px on the long side, 10% padding, no plate masking.
    let image: CGImage
    var print: VNFeaturePrintObservation?
    /// log_softmax of the car classifier logits for this crop (897 values).
    var logA: [Float]?
    /// log_softmax of the car reranker scores for this crop, background removed (1652 values).
    var logS: [Float]?
}

/// What the intel side reads for a track.
struct GallerySnapshot {
    var version: Int
    /// Best first.
    var shots: [GalleryShot]
    /// Classifier output averaged over the shots that have been classified, best first.
    var classifier: [ClassifierPrediction]
    /// Set when the first shot matched a car seen earlier.
    var reid: CachedVehicleID?

    var bestScore: Float { shots.first?.score ?? 0 }
    var bestPrint: VNFeaturePrintObservation? { shots.first(where: { $0.print != nil })?.print }
}

/// Keeps up to 4 diverse, sharp, unclipped views per vehicle track. Thread-safe.
///
/// `consider` runs on the pipeline analysis queue and only renders a crop when it would be kept. Feature prints,
/// the car classifier and re-ID lookups run afterwards on a background queue.
final class CropGallery {
    static let maxShots = 4
    static let maxSide: CGFloat = 640
    private static let padding: CGFloat = 0.10

    private struct Entry {
        var shots: [GalleryShot] = []
        var version = 0
        var lastAdd: Double = 0
        var nextID = 1
        var classifier: [ClassifierPrediction] = []
        var reid: CachedVehicleID?
    }

    private enum Plan {
        case add
        case replace(Int)
        case reject
    }

    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private var ciContext: CIContext { Imaging.context }
    private var lastRender: Double = 0
    private var minAddInterval = 0.5

    /// Shortest time between two saved views of the same vehicle (the perf profile sets it).
    func setMinAddInterval(_ seconds: Double) {
        lock.lock()
        minAddInterval = seconds
        lock.unlock()
    }

    // MARK: Reading

    func version(of trackID: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries[trackID]?.version ?? 0
    }

    func snapshot(of trackID: Int) -> GallerySnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[trackID], !entry.shots.isEmpty else { return nil }
        return GallerySnapshot(version: entry.version, shots: entry.shots.sorted { $0.score > $1.score },
                               classifier: entry.classifier, reid: entry.reid)
    }

    /// Drops galleries of tracks that no longer exist.
    func prune(keeping live: Set<Int>) {
        lock.lock()
        entries = entries.filter { live.contains($0.key) }
        lock.unlock()
    }

    // MARK: Writing (analysis queue)

    /// Call for a vehicle track with its current box. Cheap unless the view would be kept.
    func consider(trackID: Int, rect: CGRect, time: Double, view: PixelView, buffer: CVPixelBuffer) {
        let W = CGFloat(CVPixelBufferGetWidth(buffer))
        let H = CGFloat(CVPixelBufferGetHeight(buffer))
        let wPx = rect.width * W
        let hPx = rect.height * H
        let longSide = max(wPx, hPx)
        guard longSide >= 120, min(wPx, hPx) >= 56, time - lastRender >= 0.05 else { return }

        lock.lock()
        let existing = entries[trackID]
        let spacing = minAddInterval
        lock.unlock()
        if let existing, !existing.shots.isEmpty, time - existing.lastAdd < spacing { return }

        let edge: CGFloat = 0.01
        let clipped = rect.minX <= edge || rect.minY <= edge || rect.maxX >= 1 - edge || rect.maxY >= 1 - edge
        let aspect = wPx / max(hPx, 1)
        let bucket = aspect < 1.45 ? 0 : (aspect < 2.0 ? 1 : 2)
        let viewFactor: Float = bucket == 0 ? 1.0 : (bucket == 1 ? 0.92 : 0.75)
        let lap = Self.laplacianVariance(view, rect: rect)
        let sharp = min(1, log10(1 + lap) / 2.8)
        let size = Float(min(1, longSide / Self.maxSide))
        let score = size * (0.2 + 0.8 * sharp) * viewFactor * (clipped ? 0.45 : 1)
        guard score >= 0.06 else { return }

        lock.lock()
        let plan = Self.plan(shots: entries[trackID]?.shots ?? [], bucket: bucket, time: time, score: score)
        lock.unlock()
        if case .reject = plan { return }

        guard let image = renderCrop(buffer, rect: rect) else { return }
        lastRender = time

        lock.lock()
        var entry = entries[trackID] ?? Entry()
        let shot = GalleryShot(id: entry.nextID, time: time, rect: rect, aspect: aspect, bucket: bucket,
                               score: score, sharpness: lap, image: image, print: nil, logA: nil, logS: nil)
        entry.nextID += 1
        switch plan {
        case .replace(let index) where entry.shots.indices.contains(index):
            entry.shots[index] = shot
        default:
            if entry.shots.count < Self.maxShots { entry.shots.append(shot) } else { lock.unlock(); return }
        }
        entry.lastAdd = time
        entry.version += 1
        let needsReID = entry.reid == nil
        entries[trackID] = entry
        lock.unlock()

        analyseLater(trackID: trackID, shot: shot, lookupReID: needsReID)
    }

    // MARK: Selection

    /// Value of keeping a shot: its score, discounted when it duplicates another view.
    private static func value(of shot: GalleryShot, among shots: [GalleryShot]) -> Float {
        let others = shots.filter { $0.id != shot.id }
        guard !others.isEmpty else { return shot.score }
        var unique: Float = others.contains(where: { $0.bucket == shot.bucket }) ? 0.7 : 1.0
        if others.contains(where: { $0.bucket == shot.bucket && abs($0.time - shot.time) < 1.5 }) { unique = 0.55 }
        if shot.print != nil {
            let distances = others.compactMap { other -> Float? in distance(shot, other) }
            if let nearest = distances.min() {
                var widest: Float = 0
                for a in shots {
                    for b in shots where a.id < b.id {
                        if let d = distance(a, b) { widest = max(widest, d) }
                    }
                }
                if widest > 0 { unique = (unique + (0.5 + 0.5 * min(1, nearest / widest))) / 2 }
            }
        }
        return shot.score * unique
    }

    private static func distance(_ a: GalleryShot, _ b: GalleryShot) -> Float? {
        guard let x = a.print, let y = b.print else { return nil }
        var d: Float = 0
        do { try x.computeDistance(&d, to: y) } catch { return nil }
        return d
    }

    private static func plan(shots: [GalleryShot], bucket: Int, time: Double, score: Float) -> Plan {
        if shots.isEmpty { return .add }
        if shots.count < maxShots {
            // A near duplicate (same viewpoint, taken moments ago) only replaces its twin when clearly better.
            if let twin = shots.firstIndex(where: { $0.bucket == bucket && abs($0.time - time) < 1.5 }) {
                return score > shots[twin].score * 1.2 ? .replace(twin) : .reject
            }
            return .add
        }
        let candidate: Float
        if shots.contains(where: { $0.bucket == bucket && abs($0.time - time) < 1.5 }) {
            candidate = score * 0.55
        } else {
            candidate = score * (shots.contains(where: { $0.bucket == bucket }) ? 0.7 : 1.0)
        }
        var victim = 0
        var lowest = Float.greatestFiniteMagnitude
        for (i, shot) in shots.enumerated() {
            let v = value(of: shot, among: shots)
            if v < lowest {
                lowest = v
                victim = i
            }
        }
        return candidate > lowest * 1.15 ? .replace(victim) : .reject
    }

    // MARK: Rendering

    private func renderCrop(_ buffer: CVPixelBuffer, rect: CGRect) -> CGImage? {
        let W = CGFloat(CVPixelBufferGetWidth(buffer))
        let H = CGFloat(CVPixelBufferGetHeight(buffer))
        let padded = rect.insetBy(dx: -rect.width * Self.padding, dy: -rect.height * Self.padding)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        // Core Image uses a bottom-left origin.
        let crop = CGRect(x: padded.minX * W, y: (1 - padded.maxY) * H, width: padded.width * W, height: padded.height * H).integral
        guard crop.width >= 8, crop.height >= 8 else { return nil }

        var image = CIImage(cvPixelBuffer: buffer)
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let scale = min(1, Self.maxSide / max(crop.width, crop.height))
        if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        let out = CGRect(x: 0, y: 0, width: floor(crop.width * scale), height: floor(crop.height * scale))
        return ciContext.createCGImage(image, from: out)
    }

    /// Variance of the 4-neighbour Laplacian of the green channel over a sparse grid. Higher is sharper.
    static func laplacianVariance(_ view: PixelView, rect: CGRect) -> Float {
        let w = CGFloat(view.width)
        let h = CGFloat(view.height)
        let x0 = max(1, Int((rect.minX + rect.width * 0.08) * w))
        let x1 = min(view.width - 2, Int((rect.minX + rect.width * 0.92) * w))
        let y0 = max(1, Int((rect.minY + rect.height * 0.08) * h))
        let y1 = min(view.height - 2, Int((rect.minY + rect.height * 0.92) * h))
        guard x1 - x0 >= 8, y1 - y0 >= 8 else { return 0 }
        let nx = 40
        let ny = 28
        var sum = 0.0
        var sumSq = 0.0
        for j in 0..<ny {
            let y = y0 + (y1 - y0) * j / (ny - 1)
            for i in 0..<nx {
                let x = x0 + (x1 - x0) * i / (nx - 1)
                let l = 4 * view.green(x, y) - view.green(x - 1, y) - view.green(x + 1, y)
                    - view.green(x, y - 1) - view.green(x, y + 1)
                let v = Double(l)
                sum += v
                sumSq += v * v
            }
        }
        let n = Double(nx * ny)
        let mean = sum / n
        return Float(max(0, sumSq / n - mean * mean))
    }

    // MARK: Background work

    /// Classifier and feature print run as separate jobs on the ANE scheduler (classifier first, prints last), each
    /// only when it fits into the time before the next detector pass. A refused job leaves that part of the shot empty.
    private func analyseLater(trackID: Int, shot: GalleryShot, lookupReID: Bool) {
        let scheduler = ANEScheduler.shared
        let classifier = CarClassifierService.shared
        let reranker = CarRerankerService.shared
        if classifier.isAvailable {
            scheduler.submit(.classifier, maxAge: 4, work: { [self] in
                store(trackID: trackID, shotID: shot.id, scores: classifier.logScores(shot.image), reranked: false)
            })
        }
        if reranker.isAvailable {
            scheduler.submit(.reranker, maxAge: 4, work: { [self] in
                store(trackID: trackID, shotID: shot.id, scores: reranker.logScores(shot.image), reranked: true)
            })
        }
        scheduler.submit(.prints, maxAge: 4, work: { [self] in
            let print = Self.featurePrint(shot.image)
            let reid = (lookupReID && print != nil) ? ReIDCache.shared.lookup(print!) : nil
            lock.lock()
            if var entry = entries[trackID], let index = entry.shots.firstIndex(where: { $0.id == shot.id }) {
                entry.shots[index].print = print
                if let reid { entry.reid = reid }
                entry.version += 1
                entries[trackID] = entry
            }
            lock.unlock()
        })
    }

    /// Saves one crop's scores and refreshes the track's fused answer (mean over the crops scored so far).
    private func store(trackID: Int, shotID: Int, scores: [Float]?, reranked: Bool) {
        guard let scores else { return }
        let params = CarRerankerService.shared.params
        let ranker = CarRerankerService.shared
        let labels = ranker.labels.isEmpty ? CarClassifierService.shared.classLabels : ranker.labels
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[trackID], let index = entry.shots.firstIndex(where: { $0.id == shotID }) else { return }
        if reranked { entry.shots[index].logS = scores } else { entry.shots[index].logA = scores }
        let a = entry.shots.compactMap { $0.logA }.filter { $0.count == params.autovisionCount || $0.count == labels.count }
        let s = entry.shots.compactMap { $0.logS }
        let fused = CarFusion.fuse(logA: a, logS: s, labels: labels, params: params)
        if !fused.isEmpty {
            entry.classifier = fused
            CarIDDebug.shared.record(top: fused, fused: !a.isEmpty && !s.isEmpty)
        }
        entry.version += 1
        entries[trackID] = entry
    }

    private static func featurePrint(_ image: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFill
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        return request.results?.first
    }
}
