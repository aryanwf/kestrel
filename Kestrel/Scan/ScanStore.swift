import Observation
import UIKit

enum ScanKind: String, Codable {
    case model
    case clip
}

struct ScanRecord: Codable, Identifiable, Hashable, Sendable {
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
    var textured: Bool?
    var keyframeCount: Int?
}

@Observable
final class ScanStore: @unchecked Sendable {
    static let shared = ScanStore()
    private static let texturedMeshFile = "textured.bin"
    private static let textureFile = "texture.jpg"
    private static let keyframeFile = "keyframes.bin"

    private(set) var records: [ScanRecord] = []
    private(set) var thumbnailRevision = 0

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

    func saveModel(_ mesh: ScanMesh, texture: ScanTexturedModel?, keyframes: ScanKeyframeSet?, thumbnail: UIImage?,
                   sensor: DepthSensor) throws -> ScanRecord {
        let id = UUID()
        let date = Date()
        let directory = folder(for: id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = mesh.encoded()
        try data.write(to: directory.appendingPathComponent("mesh.bin"))
        if let jpeg = thumbnail?.jpegData(compressionQuality: 0.8) {
            try jpeg.write(to: directory.appendingPathComponent("thumb.jpg"))
        }
        var bytes = data.count
        if let texture { bytes += try writeTexture(texture, in: directory) }
        if let keyframes {
            let encoded = keyframes.encoded()
            try encoded.write(to: directory.appendingPathComponent(Self.keyframeFile))
            bytes += encoded.count
        }
        let size = mesh.dimensions
        var record = ScanRecord(id: id, name: defaultName(kind: .model, date: date), date: date, kind: .model,
                                sensor: sensor.title, bytes: bytes, vertexCount: mesh.vertexCount,
                                triangleCount: mesh.triangleCount, dimensions: [size.x, size.y, size.z],
                                duration: 0, frameCount: 0)
        record.textured = texture != nil
        record.keyframeCount = keyframes?.keyframes.count
        try write(record)
        let saved = record
        DispatchQueue.main.async { self.records.insert(saved, at: 0) }
        return record
    }

    private func writeTexture(_ texture: ScanTexturedModel, in directory: URL) throws -> Int {
        let encoded = texture.mesh.encoded()
        try encoded.write(to: directory.appendingPathComponent(Self.texturedMeshFile))
        try texture.jpeg.write(to: directory.appendingPathComponent(Self.textureFile))
        return encoded.count + texture.jpeg.count
    }

    func replaceTexture(_ texture: ScanTexturedModel, for record: ScanRecord) {
        let directory = folder(for: record.id)
        guard (try? writeTexture(texture, in: directory)) != nil else { return }
        let total = folderBytes(directory)
        DispatchQueue.main.async {
            guard let index = self.records.firstIndex(where: { $0.id == record.id }) else { return }
            self.records[index].textured = true
            self.records[index].bytes = total
            try? self.write(self.records[index])
        }
    }

    private func folderBytes(_ directory: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func texturedModel(for record: ScanRecord) -> ScanTexturedModel? {
        let directory = folder(for: record.id)
        guard let meshData = try? Data(contentsOf: directory.appendingPathComponent(Self.texturedMeshFile)),
              let mesh = ScanMesh(data: meshData), mesh.uvs.count == mesh.vertexCount,
              let jpeg = try? Data(contentsOf: directory.appendingPathComponent(Self.textureFile)) else { return nil }
        return ScanTexturedModel(mesh: mesh, jpeg: jpeg)
    }

    func keyframes(for record: ScanRecord) -> ScanKeyframeSet? {
        guard let data = try? Data(contentsOf: folder(for: record.id).appendingPathComponent(Self.keyframeFile)) else { return nil }
        return ScanKeyframeSet(data: data)
    }

    func hasKeyframes(_ record: ScanRecord) -> Bool {
        FileManager.default.fileExists(atPath: folder(for: record.id).appendingPathComponent(Self.keyframeFile).path)
    }

    func addClip(_ record: ScanRecord) {
        try? write(record)
        DispatchQueue.main.async { self.records.insert(record, at: 0) }
    }

    func saveThumbnail(_ image: UIImage, for id: UUID) {
        guard let jpeg = image.jpegData(compressionQuality: 0.8) else { return }
        try? jpeg.write(to: folder(for: id).appendingPathComponent("thumb.jpg"))
        DispatchQueue.main.async { self.thumbnailRevision += 1 }
    }

    func mesh(for record: ScanRecord) -> ScanMesh? {
        guard let data = try? Data(contentsOf: folder(for: record.id).appendingPathComponent("mesh.bin")) else { return nil }
        return ScanMesh(data: data)
    }

    func thumbnail(for record: ScanRecord) -> UIImage? {
        _ = thumbnailRevision
        return UIImage(contentsOfFile: folder(for: record.id).appendingPathComponent("thumb.jpg").path)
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
