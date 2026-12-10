import Foundation
import CoreGraphics

struct ReadEntry: Identifiable {
    /// Track id.
    let id: Int
    let number: Int
    let time: String
    var image: CGImage?
    var imageVersion: Int
    /// `CAR BLACK 0.49`
    var label: String
    var plateSeen: Bool
}

/// Small ring buffer of the newest vehicle tracks, for the RECENT READS panel.
/// Images are the existing (at most 384 px) crops; nothing is copied.
final class ReadsLog: ObservableObject {
    static let capacity = 4

    /// Newest first.
    @Published private(set) var recent: [ReadEntry] = []
    @Published private(set) var logged = 0

    private var seen = Set<Int>()

    /// Main thread, once per detection pass.
    func ingest(_ tracks: [Track], intel: [String: VehicleIntel] = [:]) {
        var list = recent
        var changed = false
        var count = logged

        for track in tracks where track.category == .veh {
            guard let crop = track.bestCrop, crop.image != nil else { continue }
            let hasPlate = !track.plates.isEmpty

            if !seen.contains(track.id) {
                seen.insert(track.id)
                count += 1
                list.insert(ReadEntry(id: track.id, number: count, time: Format.clock(), image: crop.image,
                                      imageVersion: crop.version, label: Self.label(track, intel[track.displayID]), plateSeen: hasPlate), at: 0)
                if list.count > Self.capacity { list.removeLast() }
                changed = true
            } else if let index = list.firstIndex(where: { $0.id == track.id }) {
                var entry = list[index]
                let label = Self.label(track, intel[track.displayID])
                if entry.imageVersion != crop.version || entry.plateSeen != hasPlate || entry.label != label {
                    entry.image = crop.image
                    entry.imageVersion = crop.version
                    entry.label = label
                    entry.plateSeen = hasPlate
                    list[index] = entry
                    changed = true
                }
            }
        }

        if changed {
            recent = list
            logged = count
        }
    }

    /// The vehicle ID when there is one (`TOYOTA CAMRY // 2018-24`), else `CAR BLACK 0.49`.
    private static func label(_ track: Track, _ info: VehicleIntel?) -> String {
        let policy = DisplayPolicy.current
        if let info, info.stage.rawValue >= VehicleStage.model.rawValue, let line = info.shownBoxLine(policy) { return line }
        var parts = [track.shownLabel(policy) ?? track.category.rawValue]
        if let colour = track.colour { parts.append(colour.rawValue) }
        parts.append(String(format: "%.2f", track.confidence))
        return parts.joined(separator: " ")
    }
}
