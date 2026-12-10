import Foundation
import CoreGraphics

/// Mutable per-track working data. Only touched on the pipeline analysis queue.
final class TrackState {
    var track: Track
    var confirmed = false
    var labelScores: [String: Float] = [:]
    var colourVotes: [Int] = []
    var signalVotes: [SignalState] = []
    var rangeHistory: [(t: Double, r: Double)] = []
    var smoothedRange: Double?
    var smoothedClosing: Double?
    var ticks = 0
    var plateHits = 0
    var plateCounted = false
    /// Plate rects relative to the vehicle, kept forever, used for masking crops.
    var knownPlateRels: [CGRect] = []
    var lastCropRender: Double = 0
    var statusMemory = StatusMemory()

    init(track: Track) {
        self.track = track
    }
}

/// IoU tracker with constant-velocity prediction.
final class Tracker {
    var confirmHits = 3
    var tentativeMaxMisses = 2
    var maxCoastSeconds = 0.6
    var iouThreshold: CGFloat = 0.2
    var minBirthConfidence: Float = 0.35

    private(set) var states: [TrackState] = []
    private(set) var totals = SessionTotals()
    private var nextID = 1
    private var counters: [TrackCategory: Int] = [:]

    static func classify(_ rawLabel: String) -> (TrackCategory, String)? {
        let name = rawLabel.lowercased().replacingOccurrences(of: "_", with: " ")
        switch name {
        case "car": return (.veh, "CAR")
        case "truck": return (.veh, "TRUCK")
        case "bus": return (.veh, "BUS")
        case "motorcycle": return (.veh, "MOTO")
        case "train": return (.veh, "TRAIN")
        case "person": return (.ped, "PERSON")
        case "bicycle": return (.cyc, "BICYCLE")
        case "traffic light": return (.sig, "SIGNAL")
        case "stop sign": return (.sgn, "STOP SIGN")
        case "parking meter": return (.sgn, "METER")
        case "fire hydrant": return (.sgn, "HYDRANT")
        case "bird", "cat", "dog", "horse", "sheep", "cow", "elephant", "bear", "zebra", "giraffe":
            return (.anm, name.uppercased())
        default: return nil
        }
    }

    var confirmedTracks: [Track] {
        states.compactMap { $0.confirmed ? $0.track : nil }
    }

    func update(_ detections: [Detection], time: Double) {
        struct Item {
            let category: TrackCategory
            let label: String
            let det: Detection
        }
        var items: [Item] = []
        items.reserveCapacity(detections.count)
        for d in detections {
            if let (cat, label) = Tracker.classify(d.label) {
                items.append(Item(category: cat, label: label, det: d))
            }
        }

        // Candidate pairs by IoU against each track's predicted rect.
        var predicted: [CGRect] = []
        predicted.reserveCapacity(states.count)
        for s in states { predicted.append(s.track.predictedRect(at: time)) }

        var pairs: [(iou: CGFloat, t: Int, d: Int)] = []
        for (ti, s) in states.enumerated() {
            for (di, item) in items.enumerated() where item.category == s.track.category {
                let v = Tracker.iou(predicted[ti], item.det.rect)
                if v >= iouThreshold { pairs.append((v, ti, di)) }
            }
        }
        pairs.sort { $0.iou > $1.iou }

        var trackTaken = [Bool](repeating: false, count: states.count)
        var detTaken = [Bool](repeating: false, count: items.count)

        for p in pairs where !trackTaken[p.t] && !detTaken[p.d] {
            trackTaken[p.t] = true
            detTaken[p.d] = true
            apply(items[p.d].det, label: items[p.d].label, to: states[p.t], predicted: predicted[p.t], time: time)
        }

        for (ti, s) in states.enumerated() where !trackTaken[ti] {
            s.track.misses += 1
            s.track.velocity = CGVector(dx: s.track.velocity.dx * 0.9, dy: s.track.velocity.dy * 0.9)
            s.track.rect = predicted[ti]
            s.track.rectTime = time
        }

        // Births.
        for (di, item) in items.enumerated() where !detTaken[di] && item.det.confidence >= minBirthConfidence {
            let track = Track(
                id: nextID, category: item.category, number: 0, label: item.label,
                confidence: item.det.confidence, rect: item.det.rect, rectTime: time,
                velocity: .zero, firstSeen: time, lastSeen: time, hits: 1, misses: 0,
                colour: nil, signal: .unknown, rangeM: nil, closingMps: nil,
                plates: [], plateChecks: 0, bestCrop: nil
            )
            nextID += 1
            let state = TrackState(track: track)
            state.labelScores[item.label] = item.det.confidence
            states.append(state)
        }

        // Deaths.
        states.removeAll { s in
            if s.confirmed {
                return time - s.track.lastSeen > maxCoastSeconds
            }
            return s.track.misses >= tentativeMaxMisses
        }
    }

    private func apply(_ det: Detection, label: String, to s: TrackState, predicted: CGRect, time: Double) {
        let old = s.track
        let alpha: CGFloat = 0.6
        let rect = CGRect(
            x: predicted.minX + (det.rect.minX - predicted.minX) * alpha,
            y: predicted.minY + (det.rect.minY - predicted.minY) * alpha,
            width: predicted.width + (det.rect.width - predicted.width) * alpha,
            height: predicted.height + (det.rect.height - predicted.height) * alpha
        )

        let dt = time - old.rectTime
        var velocity = old.velocity
        if dt > 0.002 && dt < 0.3 {
            let raw = CGVector(
                dx: (rect.midX - old.rect.midX) / CGFloat(dt),
                dy: (rect.midY - old.rect.midY) / CGFloat(dt)
            )
            velocity = CGVector(dx: old.velocity.dx * 0.6 + raw.dx * 0.4, dy: old.velocity.dy * 0.6 + raw.dy * 0.4)
        } else if dt >= 0.3 {
            velocity = .zero
        }

        // Label vote, decayed so a class change can win over time.
        for key in Array(s.labelScores.keys) {
            s.labelScores[key] = (s.labelScores[key] ?? 0) * 0.9
        }
        s.labelScores[label, default: 0] += det.confidence
        if let best = s.labelScores.max(by: { $0.value < $1.value }) {
            s.track.label = best.key
        }

        s.track.rect = rect
        s.track.rectTime = time
        s.track.velocity = velocity
        s.track.confidence = old.confidence * 0.7 + det.confidence * 0.3
        s.track.lastSeen = time
        s.track.hits += 1
        s.track.misses = 0

        if !s.confirmed && s.track.hits >= confirmHits {
            s.confirmed = true
            let n = (counters[s.track.category] ?? 0) + 1
            counters[s.track.category] = n
            s.track.number = n
            totals.add(s.track.category)
        }
    }

    /// Counts a plate for a vehicle once (called by the pipeline).
    func countPlate() {
        totals.plates += 1
    }

    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        if inter.isNull || inter.isEmpty { return 0 }
        let ia = inter.width * inter.height
        let union = a.width * a.height + b.width * b.height - ia
        return union > 0 ? ia / union : 0
    }
}
