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
    var plateMasked: Bool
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
    func ingest(_ tracks: [Track]) {
        var list = recent
        var changed = false
        var count = logged

        for track in tracks where track.category == .veh {
            guard let crop = track.bestCrop, crop.image != nil else { continue }
            let masked = crop.plateMasked || !track.plates.isEmpty

            if !seen.contains(track.id) {
                seen.insert(track.id)
                count += 1
                list.insert(ReadEntry(id: track.id, number: count, time: Format.clock(), image: crop.image,
                                      imageVersion: crop.version, label: Self.label(track), plateMasked: masked), at: 0)
                if list.count > Self.capacity { list.removeLast() }
                changed = true
            } else if let index = list.firstIndex(where: { $0.id == track.id }) {
                var entry = list[index]
                if entry.imageVersion != crop.version || entry.plateMasked != masked {
                    entry.image = crop.image
                    entry.imageVersion = crop.version
                    entry.label = Self.label(track)
                    entry.plateMasked = masked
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

    private static func label(_ track: Track) -> String {
        var parts = [track.label]
        if let colour = track.colour { parts.append(colour.rawValue) }
        parts.append(String(format: "%.2f", track.confidence))
        return parts.joined(separator: " ")
    }
}
