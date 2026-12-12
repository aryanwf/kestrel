import SwiftUI
import SceneKit
import QuickLook
import ARKit

struct ScanSceneView: UIViewRepresentable {
    let bundle: ScanSceneBundle
    let shading: ScanShading

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.scene = bundle.scene
        view.pointOfView = bundle.camera
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = UIColor(red: 0.03, green: 0.04, blue: 0.06, alpha: 1)
        view.defaultCameraController.target = bundle.centre
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        bundle.apply(shading)
    }
}

struct ScanShareSheet: UIViewControllerRepresentable {
    let urls: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ScanARPreview: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            ARQuickLookPreviewItem(fileAt: url)
        }
    }
}

private struct ExportedFiles: Identifiable {
    let id = UUID()
    let urls: [URL]
}

private struct ARFile: Identifiable {
    let id = UUID()
    let url: URL
}

struct ScanViewerView: View {
    let record: ScanRecord
    @ObservedObject private var store = ScanStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var mesh: ScanMesh?
    @State private var textured: ScanTexturedModel?
    @State private var texturing = false
    @State private var textureProgress = 0.0
    @State private var bundle: ScanSceneBundle?
    @State private var shading = ScanShading.colour
    @State private var exporting = false
    @State private var shared: ExportedFiles?
    @State private var arFile: ARFile?
    @State private var renaming = false
    @State private var draftName = ""
    @State private var confirmDelete = false
    @State private var failed = false
    @State private var exportFailed = false
    @StateObject private var html = ScanHTMLController()

    private var current: ScanRecord {
        store.records.first { $0.id == record.id } ?? record
    }

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.04, blue: 0.06).ignoresSafeArea()
            if let bundle {
                ScanSceneView(bundle: bundle, shading: shading)
                    .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
            VStack {
                topBar
                Spacer()
                bottomBar
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .environment(\.colorScheme, .dark)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            let loaded = await Task.detached(priority: .userInitiated) { () -> (ScanMesh, ScanTexturedModel?)? in
                guard let mesh = ScanStore.shared.mesh(for: record) else { return nil }
                return (mesh, ScanStore.shared.texturedModel(for: record))
            }.value
            guard let loaded else {
                failed = true
                return
            }
            mesh = loaded.0
            textured = loaded.1
            show(ScanSceneBundle(mesh: loaded.0, texture: loaded.1))
        }
        .sheet(item: $shared) { ScanShareSheet(urls: $0.urls) }
        .scanHTMLPresentation(html)
        .fullScreenCover(item: $arFile) { file in
            ScanARPreview(url: file.url).ignoresSafeArea()
        }
        .alert("Rename scan", isPresented: $renaming) {
            TextField("Name", text: $draftName)
            Button("Save") { store.rename(current, to: draftName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete this scan?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                store.delete(current)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("The scan could not be opened", isPresented: $failed) {
            Button("OK") { dismiss() }
        }
        .alert("The file could not be created", isPresented: $exportFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            circleButton("chevron.down", label: "Close") { dismiss() }
            VStack(alignment: .leading, spacing: 2) {
                Text(current.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text(detail)
                    .font(HUDStyle.font(11, .medium))
                    .foregroundColor(HUDStyle.fgDim)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            circleButton("pencil", label: "Rename") {
                draftName = current.name
                renaming = true
            }
            circleButton("trash", label: "Delete") { confirmDelete = true }
        }
    }

    private var detail: String {
        let size = current.dimensions
        var parts = ["\(current.triangleCount / 1000)k triangles"]
        if size.count == 3 {
            let metric = Settings.isMetric
            let values = size.map { metric ? "\(Int(($0 * 100).rounded()))" : "\(Int(($0 * 39.3701).rounded()))" }
            parts.append(values.joined(separator: " \u{00D7} ") + (metric ? " cm" : " in"))
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                ForEach(bundle?.shadings ?? [.colour]) { option in
                    Button { shading = option } label: {
                        Text(option.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(shading == option ? .black : .white)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(Capsule().fill(shading == option ? AnyShapeStyle(NightVisionStyle.tint) : AnyShapeStyle(Material.ultraThinMaterial)))
                    }
                }
            }
            HStack(spacing: 10) {
                actionButton("arkit", "View in AR") { prepare(.usdz) { arFile = ARFile(url: $0[0]) } }
                if store.hasKeyframes(current) {
                    actionButton("photo", "Re-texture") { retexture() }
                }
                Menu {
                    ForEach(ScanExportFormat.allCases) { format in
                        Button(format.title) { prepare(format) { shared = ExportedFiles(urls: $0) } }
                    }
                    Menu("HTML (3D viewer)") {
                        ForEach(ScanHTMLDetail.allCases) { detail in
                            Button(detail.title) { html.exportModel(current, mesh: mesh, detail: detail, outcome: .share) }
                        }
                        Divider()
                        Button("Preview", systemImage: "safari") { html.exportModel(current, mesh: mesh, detail: .standard, outcome: .preview) }
                    }
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .background(Capsule().fill(.ultraThinMaterial))
                }
            }
            .opacity(exporting || texturing || html.busy ? 0.4 : 1)
            .disabled(exporting || texturing || html.busy || mesh == nil)
            if texturing {
                Text("Building texture\u{2026} \(Int((textureProgress * 100).rounded()))%")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(HUDStyle.fgDim)
            } else if exporting {
                Text("Preparing the file")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(HUDStyle.fgDim)
            }
        }
    }

    private func actionButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .background(Capsule().fill(.ultraThinMaterial))
        }
    }

    private func circleButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .background(Circle().fill(.ultraThinMaterial))
        }
        .accessibilityLabel(label)
    }

    private func prepare(_ format: ScanExportFormat, then finish: @escaping ([URL]) -> Void) {
        guard let mesh, !exporting, !texturing else { return }
        exporting = true
        let name = current.name
        let texture = textured
        Task {
            let urls = try? await Task.detached(priority: .userInitiated) {
                try ScanExporter.export(mesh, textured: texture, name: name, format: format)
            }.value
            exporting = false
            if let urls, !urls.isEmpty { finish(urls) } else { exportFailed = true }
        }
    }

    private func show(_ loaded: ScanSceneBundle) {
        bundle = loaded
        shading = loaded.hasTexture ? .textured : .colour
    }

    private func retexture() {
        guard let mesh, !exporting, !texturing else { return }
        texturing = true
        textureProgress = 0
        let record = current
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> ScanTexturedModel? in
                guard let set = ScanStore.shared.keyframes(for: record) else { return nil }
                return ScanTexturing.build(mesh: mesh, set: set) { value in
                    DispatchQueue.main.async { textureProgress = value }
                }
            }.value
            texturing = false
            guard let result else {
                exportFailed = true
                return
            }
            textured = result
            ScanStore.shared.replaceTexture(result, for: record)
            let rebuilt = ScanSceneBundle(mesh: mesh, texture: result)
            if let thumbnail = rebuilt.snapshot(size: CGSize(width: 512, height: 512)) {
                ScanStore.shared.saveThumbnail(thumbnail, for: record.id)
            }
            show(rebuilt)
        }
    }
}
