import Foundation
import QuartzCore
import os
import SwiftUI
import UniformTypeIdentifiers

struct SessionLogEntry: Codable {
    var id: String
    var category: String
    var label: String
    var colour: String?
    var firstSeen: Date
    var lastSeen: Date
    var minRangeM: Double?
    var intel: String?
    var make: String?
    var model: String?
    var generation: String?
    var years: String?
    var trim: String?

    var idConfidence: Double?

    var idStage: String?
    var status: String?
}

final class SessionLog: Sendable {
    static let shared = SessionLog()
    static let maxEntries = 2000

    private struct Entries {
        var byTrack: [Int: SessionLogEntry] = [:]
        var order: [Int] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: Entries())

    private let clockOffset = Date().timeIntervalSinceReferenceDate - CACurrentMediaTime()

    var count: Int {
        state.withLock { $0.order.count }
    }

    func record(_ tracks: [Track], intel: (String) -> VehicleIntel?) {
        let infos = tracks.map { $0.category == .veh ? intel($0.displayID) : nil }
        let clockOffset = clockOffset
        state.withLock { log in
            for (t, info) in zip(tracks, infos) {
                let first = Date(timeIntervalSinceReferenceDate: t.firstSeen + clockOffset)
                let last = Date(timeIntervalSinceReferenceDate: t.lastSeen + clockOffset)
                let text = info?.display
                if var e = log.byTrack[t.id] {
                    e.label = t.label
                    e.colour = t.colour?.rawValue ?? e.colour
                    e.lastSeen = last
                    if let r = t.rangeM { e.minRangeM = min(e.minRangeM ?? r, r) }
                    e.intel = text ?? e.intel
                    if let info, info.stage != .pending { Self.apply(info, to: &e) }
                    e.status = t.status?.label ?? e.status
                    log.byTrack[t.id] = e
                } else {
                    log.byTrack[t.id] = SessionLogEntry(
                        id: t.displayID, category: t.category.rawValue, label: t.label, colour: t.colour?.rawValue,
                        firstSeen: first, lastSeen: last, minRangeM: t.rangeM, intel: text, status: t.status?.label
                    )
                    if let info, info.stage != .pending, var fresh = log.byTrack[t.id] {
                        Self.apply(info, to: &fresh)
                        log.byTrack[t.id] = fresh
                    }
                    log.order.append(t.id)
                }
            }
            while log.order.count > Self.maxEntries {
                log.byTrack[log.order.removeFirst()] = nil
            }
        }
    }

    private static func apply(_ info: VehicleIntel, to e: inout SessionLogEntry) {
        e.make = info.make.isEmpty ? e.make : info.make
        e.model = info.model.isEmpty ? e.model : info.model
        e.generation = info.generation.isEmpty ? e.generation : info.generation
        e.years = info.years.isEmpty ? e.years : info.years
        e.trim = info.trim.isEmpty ? e.trim : info.trim
        e.idConfidence = info.confidence
        e.idStage = Self.stageName(info.stage)
    }

    private static func stageName(_ stage: VehicleStage) -> String {
        switch stage {
        case .pending: return "PENDING"
        case .unresolved: return "UNRESOLVED"
        case .makeOnly: return "MAKE"
        case .model: return "MODEL"
        case .generation: return "GENERATION"
        case .confirmed: return "CONFIRMED"
        }
    }

    func clear() {
        state.withLock {
            $0.byTrack.removeAll()
            $0.order.removeAll()
        }
    }

    private func sorted() -> [SessionLogEntry] {
        state.withLock { log in log.order.compactMap { log.byTrack[$0] } }
    }

    func csv() -> String {
        let iso = ISO8601DateFormatter()
        func field(_ s: String?) -> String {
            let v = s ?? ""
            guard v.contains(",") || v.contains("\"") || v.contains("\n") else { return v }
            return "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var lines = ["id,category,label,colour,first_seen,last_seen,duration_s,min_range_m,intel,make,model,generation,years,trim,id_confidence,id_stage,status"]
        for e in sorted() {
            let cols = [
                field(e.id), field(e.category), field(e.label), field(e.colour),
                iso.string(from: e.firstSeen), iso.string(from: e.lastSeen),
                String(format: "%.1f", e.lastSeen.timeIntervalSince(e.firstSeen)),
                e.minRangeM.map { String(format: "%.1f", $0) } ?? "",
                field(e.intel), field(e.make), field(e.model), field(e.generation), field(e.years), field(e.trim),
                e.idConfidence.map { String(format: "%.2f", $0) } ?? "", field(e.idStage), field(e.status),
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
