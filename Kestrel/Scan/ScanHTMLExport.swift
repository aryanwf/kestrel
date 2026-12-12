import Foundation
import SwiftUI
import UIKit
import WebKit
import simd

enum ScanHTMLDetail: CaseIterable, Identifiable {
    case standard
    case full

    var id: Self { self }

    var title: String {
        switch self {
        case .standard: return "Standard (smaller file)"
        case .full: return "Full detail"
        }
    }

    var textureSide: Int? {
        switch self {
        case .standard: return 2048
        case .full: return nil
        }
    }

    var triangleLimit: Int {
        switch self {
        case .standard: return 100_000
        case .full: return .max
        }
    }
}

struct ClipPointFrames {
    var counts: [Int]
    var positions: [SIMD3<Float>]
    var colours: [SIMD3<UInt8>]
    var framesPerSecond: Double

    var duration: Double { Double(max(counts.count - 1, 0)) / framesPerSecond }
}

enum ScanHTMLError: Error {
    case missingTemplate
    case failed
}

enum ScanHTMLExporter {
    private static let metaToken = "__KESTREL_META__"
    private static let dataToken = "__KESTREL_DATA__"
    private static let textureToken = "__KESTREL_TEXTURE__"

    static func export(_ mesh: ScanMesh, textured: ScanTexturedModel?, name: String, date: Date, detail: ScanHTMLDetail) throws -> URL {
        let reduced = textured?.mesh ?? ScanMeshProcessor.decimated(mesh, maxTriangles: detail.triangleLimit)
        guard reduced.vertexCount > 0, reduced.triangleCount > 0 else { throw ScanHTMLError.failed }
        let box = reduced.bounds
        var blob = quantisedPositions(reduced.positions, low: box.low, high: box.high)
        blob.append(colourBytes(reduced.colours))
        pad(&blob)
        let usesShortIndices = reduced.vertexCount <= 65_536
        if usesShortIndices {
            blob.append(reduced.indices.map { UInt16($0) }.withUnsafeBytes { Data($0) })
        } else {
            blob.append(reduced.indices.withUnsafeBytes { Data($0) })
        }
        var meta: [String: Any] = [
            "kind": "mesh",
            "name": name,
            "date": isoString(date),
            "vertices": reduced.vertexCount,
            "triangles": reduced.triangleCount,
            "indexBytes": usesShortIndices ? 2 : 4,
            "box": boxDictionary(low: box.low, high: box.high),
        ]
        var texture: Data?
        if let textured {
            pad(&blob)
            meta["texture"] = true
            meta["uvOffset"] = blob.count
            blob.append(quantisedUVs(reduced.uvs))
            texture = detail.textureSide.map { resized(textured.jpeg, side: $0) } ?? textured.jpeg
        }
        return try write(meta: meta, blob: blob, name: name, texture: texture)
    }

    static func export(_ frames: ClipPointFrames, name: String, date: Date) throws -> URL {
        guard !frames.positions.isEmpty, frames.positions.count == frames.colours.count else { throw ScanHTMLError.failed }
        var low = frames.positions[0]
        var high = low
        for position in frames.positions {
            low = simd_min(low, position)
            high = simd_max(high, position)
        }
        var blob = quantisedPositions(frames.positions, low: low, high: high)
        blob.append(colourBytes(frames.colours.map { SIMD4($0.x, $0.y, $0.z, 255) }))
        let meta: [String: Any] = [
            "kind": "clip",
            "name": name,
            "date": isoString(date),
            "vertices": frames.positions.count,
            "triangles": 0,
            "frameCounts": frames.counts,
            "fps": frames.framesPerSecond,
            "duration": frames.duration,
            "box": boxDictionary(low: low, high: high),
        ]
        return try write(meta: meta, blob: blob, name: name, texture: nil)
    }

    private static func write(meta: [String: Any], blob: Data, name: String, texture: Data?) throws -> URL {
        guard let templateURL = Bundle.main.url(forResource: "ScanViewer", withExtension: "html"),
              let template = try? String(contentsOf: templateURL, encoding: .utf8) else { throw ScanHTMLError.missingTemplate }
        var fullMeta = meta
        fullMeta["rawBytes"] = blob.count
        var payload = blob
        fullMeta["compression"] = "none"
        if let compressed = try? (blob as NSData).compressed(using: .zlib) as Data, compressed.count < blob.count {
            payload = compressed
            fullMeta["compression"] = "deflate-raw"
        }
        let metaData = try JSONSerialization.data(withJSONObject: fullMeta, options: [.sortedKeys])
        guard let metaText = String(data: metaData, encoding: .utf8)?.replacingOccurrences(of: "</", with: "<\\/") else {
            throw ScanHTMLError.failed
        }
        let html = template
            .replacingOccurrences(of: metaToken, with: metaText)
            .replacingOccurrences(of: dataToken, with: payload.base64EncodedString())
            .replacingOccurrences(of: textureToken, with: texture?.base64EncodedString() ?? "")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ScanExports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(ScanExporter.fileName(name) + ".html")
        try html.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func quantisedPositions(_ positions: [SIMD3<Float>], low: SIMD3<Float>, high: SIMD3<Float>) -> Data {
        let size = simd_max(high - low, SIMD3(repeating: 1e-6))
        var values = [UInt16](repeating: 0, count: positions.count * 3)
        for (i, position) in positions.enumerated() {
            let unit = (position - low) / size
            values[i * 3] = UInt16(max(0, min(65535, (unit.x * 65535).rounded())))
            values[i * 3 + 1] = UInt16(max(0, min(65535, (unit.y * 65535).rounded())))
            values[i * 3 + 2] = UInt16(max(0, min(65535, (unit.z * 65535).rounded())))
        }
        var data = values.withUnsafeBytes { Data($0) }
        pad(&data)
        return data
    }

    private static func quantisedUVs(_ coordinates: [SIMD2<Float>]) -> Data {
        var values = [UInt16](repeating: 0, count: coordinates.count * 2)
        for (i, coordinate) in coordinates.enumerated() {
            values[i * 2] = UInt16(max(0, min(65535, (coordinate.x * 65535).rounded())))
            values[i * 2 + 1] = UInt16(max(0, min(65535, (coordinate.y * 65535).rounded())))
        }
        var data = values.withUnsafeBytes { Data($0) }
        pad(&data)
        return data
    }

    private static func resized(_ jpeg: Data, side: Int) -> Data {
        guard let image = UIImage(data: jpeg), Int(max(image.size.width, image.size.height)) > side else { return jpeg }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: side, height: side)
        let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return scaled.jpegData(compressionQuality: 0.85) ?? jpeg
    }

    private static func colourBytes(_ colours: [SIMD4<UInt8>]) -> Data {
        var bytes = [UInt8](repeating: 0, count: colours.count * 3)
        for (i, colour) in colours.enumerated() {
            bytes[i * 3] = colour.x
            bytes[i * 3 + 1] = colour.y
            bytes[i * 3 + 2] = colour.z
        }
        return Data(bytes)
    }

    private static func pad(_ data: inout Data) {
        let remainder = data.count % 4
        if remainder != 0 { data.append(Data(count: 4 - remainder)) }
    }

    private static func boxDictionary(low: SIMD3<Float>, high: SIMD3<Float>) -> [String: [Double]] {
        [
            "min": [Double(low.x), Double(low.y), Double(low.z)],
            "max": [Double(high.x), Double(high.y), Double(high.z)],
        ]
    }

    private static func isoString(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

struct HTMLFile: Identifiable {
    let id = UUID()
    let url: URL
}

@MainActor
final class ScanHTMLController: ObservableObject {
    enum Outcome {
        case share
        case preview
    }

    @Published var shared: HTMLFile?
    @Published var preview: HTMLFile?
    @Published var failed = false
    @Published private(set) var busy = false

    func exportModel(_ record: ScanRecord, mesh: ScanMesh? = nil, detail: ScanHTMLDetail, outcome: Outcome) {
        run(outcome) {
            guard let source = mesh ?? ScanStore.shared.mesh(for: record) else { throw ScanHTMLError.failed }
            return try ScanHTMLExporter.export(source, textured: ScanStore.shared.texturedModel(for: record), name: record.name,
                                               date: record.date, detail: detail)
        }
    }

    func exportClip(_ record: ScanRecord, player: ClipPlayer? = nil, outcome: Outcome) {
        run(outcome) {
            guard let source = player ?? ClipPlayer(record: record),
                  let frames = source.exportPointFrames() else { throw ScanHTMLError.failed }
            return try ScanHTMLExporter.export(frames, name: record.name, date: record.date)
        }
    }

    private func run(_ outcome: Outcome, work: @escaping @Sendable () throws -> URL) {
        guard !busy else { return }
        busy = true
        Task {
            let url = try? await Task.detached(priority: .userInitiated) { try work() }.value
            busy = false
            guard let url else {
                failed = true
                return
            }
            switch outcome {
            case .share: shared = HTMLFile(url: url)
            case .preview: preview = HTMLFile(url: url)
            }
        }
    }
}

private struct ScanHTMLPresentation: ViewModifier {
    @ObservedObject var controller: ScanHTMLController

    func body(content: Content) -> some View {
        content
            .sheet(item: $controller.shared) { ScanShareSheet(urls: [$0.url]) }
            .sheet(item: $controller.preview) { file in
                ScanHTMLWebView(url: file.url)
                    .ignoresSafeArea()
                    .presentationDragIndicator(.visible)
            }
            .alert("The HTML file could not be created", isPresented: $controller.failed) {
                Button("OK", role: .cancel) {}
            }
            .overlay {
                if controller.busy {
                    HStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text("Preparing the HTML file")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .background(Capsule().fill(.ultraThinMaterial))
                    .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    func scanHTMLPresentation(_ controller: ScanHTMLController) -> some View {
        modifier(ScanHTMLPresentation(controller: controller))
    }
}

struct ScanHTMLWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.isOpaque = false
        view.backgroundColor = UIColor(red: 0.02, green: 0.03, blue: 0.05, alpha: 1)
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}
