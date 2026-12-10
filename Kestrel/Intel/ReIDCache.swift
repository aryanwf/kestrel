import Foundation
import Vision

/// What we remember about a car that was identified earlier.
struct CachedVehicleID: Equatable {
    var make: String
    var model: String
    var generation: String
    var years: String
    var trim: String
    var confidence: Double
}

/// Small LRU of image feature print -> vehicle ID, so a car that comes back (new track id) gets its old ID at once.
/// Thread-safe. Feature prints use revision 2 (normalised, distances 0...2).
final class ReIDCache {
    static let shared = ReIDCache()

    /// Euclidean distance under which two crops count as the same car. Tight on purpose: a wrong inherited ID is worse than none.
    static let threshold: Float = 0.40
    static let capacity = 64

    private struct Entry {
        var print: VNFeaturePrintObservation
        var id: CachedVehicleID
        var used: Double
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var clock: Double = 0

    private func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float? {
        var d: Float = 0
        do { try a.computeDistance(&d, to: b) } catch { return nil }
        return d
    }

    func lookup(_ print: VNFeaturePrintObservation) -> CachedVehicleID? {
        lock.lock()
        defer { lock.unlock() }
        var best: (index: Int, d: Float)?
        for (i, entry) in entries.enumerated() {
            guard let d = distance(print, entry.print), d <= Self.threshold else { continue }
            if best == nil || d < best!.d { best = (i, d) }
        }
        guard let best else { return nil }
        clock += 1
        entries[best.index].used = clock
        return entries[best.index].id
    }

    func store(_ print: VNFeaturePrintObservation, id: CachedVehicleID) {
        lock.lock()
        defer { lock.unlock() }
        clock += 1
        // Same car seen again: refresh the old entry instead of adding a twin.
        for (i, entry) in entries.enumerated() {
            if let d = distance(print, entry.print), d <= Self.threshold * 0.6 {
                if id.confidence >= entry.id.confidence { entries[i].id = id }
                entries[i].print = print
                entries[i].used = clock
                return
            }
        }
        entries.append(Entry(print: print, id: id, used: clock))
        if entries.count > Self.capacity {
            if let oldest = entries.indices.min(by: { entries[$0].used < entries[$1].used }) {
                entries.remove(at: oldest)
            }
        }
    }
}
