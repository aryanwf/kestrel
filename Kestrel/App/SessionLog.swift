import Foundation
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// One row per tracked object. Deliberately holds no plate text and no images.
struct SessionLogEntry: Codable {
    var id: String
    var category: String
    var label: String
    var colour: String?
    var firstSeen: Date
    var lastSeen: Date
    var minRangeM: Double?
    var intel: String?
    var status: String?
}

/// In-memory log of track summaries for the current session, capped in size. Thread-safe.
final class SessionLog: @unchecked Sendable {
    static let shared = SessionLog()
    static let maxEntries = 2000

    private let lock = NSLock()
    private var entries: [Int: SessionLogEntry] = [:]
    private var order: [Int] = []
    /// Converts the CACurrentMediaTime clock used by tracks to wall-clock time.
    private let clockOffset = Date().timeIntervalSinceReferenceDate - CACurrentMediaTime()

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return order.count
    }

    /// Call with the confirmed tracks of each snapshot. `intelText` returns the intel text for a track's displayID.
    func record(_ tracks: [Track], intelText: (String) -> String?) {
        lock.lock()
        defer { lock.unlock() }
        for t in tracks {
            let first = Date(timeIntervalSinceReferenceDate: t.firstSeen + clockOffset)
            let last = Date(timeIntervalSinceReferenceDate: t.lastSeen + clockOffset)
            let text = t.category == .veh ? intelText(t.displayID) : nil
            if var e = entries[t.id] {
                e.label = t.label
                e.colour = t.colour?.rawValue ?? e.colour
                e.lastSeen = last
                if let r = t.rangeM { e.minRangeM = min(e.minRangeM ?? r, r) }
                e.intel = text ?? e.intel
                e.status = t.status?.label ?? e.status
                entries[t.id] = e
            } else {
                entries[t.id] = SessionLogEntry(
                    id: t.displayID, category: t.category.rawValue, label: t.label, colour: t.colour?.rawValue,
                    firstSeen: first, lastSeen: last, minRangeM: t.rangeM, intel: text, status: t.status?.label
                )
                order.append(t.id)
            }
        }
        while order.count > Self.maxEntries {
            entries[order.removeFirst()] = nil
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        lock.unlock()
    }

    private func sorted() -> [SessionLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return order.compactMap { entries[$0] }
    }

    // MARK: Export

    func csv() -> String {
        let iso = ISO8601DateFormatter()
        func field(_ s: String?) -> String {
            let v = s ?? ""
            guard v.contains(",") || v.contains("\"") || v.contains("\n") else { return v }
            return "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var lines = ["id,category,label,colour,first_seen,last_seen,duration_s,min_range_m,intel,status"]
        for e in sorted() {
            let cols = [
                field(e.id), field(e.category), field(e.label), field(e.colour),
                iso.string(from: e.firstSeen), iso.string(from: e.lastSeen),
                String(format: "%.1f", e.lastSeen.timeIntervalSince(e.firstSeen)),
                e.minRangeM.map { String(format: "%.1f", $0) } ?? "",
                field(e.intel), field(e.status),
            ]
            lines.append(cols.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func json() -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(sorted())) ?? Data("[]".utf8)
    }

    fileprivate func writeTemp(_ name: String, _ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        return url
    }
}

/// Share sheet payloads for `ShareLink`. The file is written when the user shares.
struct SessionLogCSV: Transferable {
    let log: SessionLog

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .commaSeparatedText) { item in
            SentTransferredFile(try item.log.writeTemp("kestrel-session.csv", Data(item.log.csv().utf8)))
        }
    }
}

struct SessionLogJSON: Transferable {
    let log: SessionLog

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { item in
            SentTransferredFile(try item.log.writeTemp("kestrel-session.json", item.log.json()))
        }
    }
}
