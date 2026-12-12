import UIKit

enum ScanKind: String, Codable {
    case model
    case clip
}

struct ScanRecord: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var date: Date
    var kind: ScanKind
    var sensor: String
    var bytes: Int
    var vertexCount: Int
    var triangleCount: Int
    var dimensions: [Float]
    var duration: Double
    var frameCount: Int
}

final class ScanStore: ObservableObject {
    static let shared = ScanStore()

    @Published private(set) var records: [ScanRecord] = []

    private let root: URL
    private let ioQueue = DispatchQueue(label: "kestrel.scan.store", qos: .utility)

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = base.appendingPathComponent("Scans", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        records = loadRecords()
    }

    func folder(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func loadRecords() -> [ScanRecord] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")) else { return nil }
            return try? decoder.decode(ScanRecord.self, from: data)
        }
        .sorted { $0.date > $1.date }
    }

    private func write(_ record: ScanRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: folder(for: record.id).appendingPathComponent("info.json"))
    }

    func defaultName(kind: ScanKind, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM HH:mm"
        return (kind == .model ? "Scan " : "3D clip ") + formatter.string(from: date)
    }

    func saveModel(_ mesh: ScanMesh, thumbnail: UIImage?, sensor: DepthSensor) throws -> ScanRecord {
        let id = UUID()
        let date = Date()
        let directory = folder(for: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = mesh.encoded()
        try data.write(to: directory.appendingPathComponent("mesh.bin"))
        if let jpeg = thumbnail?.jpegData(compressionQuality: 0.8) {
            try jpeg.write(to: directory.appendingPathComponent("thumb.jpg"))
        }
        let size = mesh.dimensions
        let record = ScanRecord(id: id, name: defaultName(kind: .model, date: date), date: date, kind: .model,
                                sensor: sensor.title, bytes: data.count, vertexCount: mesh.vertexCount,
                                triangleCount: mesh.triangleCount, dimensions: [size.x, size.y, size.z],
                                duration: 0, frameCount: 0)
        try write(record)
        DispatchQueue.main.async { self.records.insert(record, at: 0) }
        return record
    }

    func addClip(_ record: ScanRecord) {
        try? write(record)
        DispatchQueue.main.async { self.records.insert(record, at: 0) }
    }

    func saveThumbnail(_ image: UIImage, for id: UUID) {
        guard let jpeg = image.jpegData(compressionQuality: 0.8) else { return }
        try? jpeg.write(to: folder(for: id).appendingPathComponent("thumb.jpg"))
        DispatchQueue.main.async { self.objectWillChange.send() }
    }

    func mesh(for record: ScanRecord) -> ScanMesh? {
        guard let data = try? Data(contentsOf: folder(for: record.id).appendingPathComponent("mesh.bin")) else { return nil }
        return ScanMesh(data: data)
    }

    func thumbnail(for record: ScanRecord) -> UIImage? {
        UIImage(contentsOfFile: folder(for: record.id).appendingPathComponent("thumb.jpg").path)
    }

    func rename(_ record: ScanRecord, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        records[index].name = trimmed
        try? write(records[index])
    }

    func delete(_ record: ScanRecord) {
        records.removeAll { $0.id == record.id }
        let url = folder(for: record.id)
        ioQueue.async { try? FileManager.default.removeItem(at: url) }
    }
}
