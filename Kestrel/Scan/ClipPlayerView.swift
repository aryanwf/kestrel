import SwiftUI
import MetalKit

struct ClipCanvas: UIViewRepresentable {
    let player: ClipPlayer

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.backgroundColor = .black
        context.coordinator.renderer = ClipRenderer(view: view, player: player)
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pinch(_:)))
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.reset))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
        view.addGestureRecognizer(doubleTap)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        uiView.isPaused = true
        uiView.delegate = nil
        coordinator.renderer = nil
    }

    final class Coordinator: NSObject {
        var renderer: ClipRenderer?

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let translation = gesture.translation(in: view)
            renderer?.orbit(by: CGSize(width: translation.x, height: translation.y))
            gesture.setTranslation(.zero, in: view)
        }

        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            renderer?.pinch(by: gesture.scale)
            gesture.scale = 1
        }

        @objc func reset() {
            renderer?.resetView()
        }
    }
}

struct ClipPlayerView: View {
    let record: ScanRecord
    @ObservedObject private var store = ScanStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var player: ClipPlayer?
    @State private var loadFailed = false
    @State private var shared: URL?
    @State private var exporting = false
    @State private var exportFailed = false
    @State private var renaming = false
    @State private var draftName = ""
    @State private var confirmDelete = false
    @StateObject private var html = ScanHTMLController()

    private var current: ScanRecord {
        store.records.first { $0.id == record.id } ?? record
    }

    var body: some View {
        ZStack {
            Color(red: 0.02, green: 0.03, blue: 0.05).ignoresSafeArea()
            if let player {
                ClipCanvas(player: player).ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
            VStack {
                topBar
                Spacer()
                if let player {
                    ClipControls(player: player, exporting: exporting || html.busy, onExport: export,
                                 onHTML: {
                                    player.pause()
                                    html.exportClip(current, player: player, outcome: $0)
                                })
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .environment(\.colorScheme, .dark)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            let loaded = await Task.detached(priority: .userInitiated) { ClipPlayer(record: record) }.value
            if let loaded { player = loaded } else { loadFailed = true }
        }
        .onDisappear { player?.pause() }
        .scanHTMLPresentation(html)
        .sheet(item: Binding(get: { shared.map { SharedURL(url: $0) } }, set: { if $0 == nil { shared = nil } })) {
            ScanShareSheet(urls: [$0.url])
        }
        .alert("Rename clip", isPresented: $renaming) {
            TextField("Name", text: $draftName)
            Button("Save") { store.rename(current, to: draftName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete this clip?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                store.delete(current)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("The clip could not be opened", isPresented: $loadFailed) {
            Button("OK") { dismiss() }
        }
        .alert("The frame could not be exported", isPresented: $exportFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            button("chevron.down", label: "Close") { dismiss() }
            VStack(alignment: .leading, spacing: 2) {
                Text(current.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text("\(current.frameCount) frames \u{00B7} " + ByteCountFormatter.string(fromByteCount: Int64(current.bytes), countStyle: .file))
                    .font(HUDStyle.font(11, .medium))
                    .foregroundColor(HUDStyle.fgDim)
            }
            Spacer(minLength: 8)
            button("pencil", label: "Rename") {
                draftName = current.name
                renaming = true
            }
            button("trash", label: "Delete") { confirmDelete = true }
        }
    }

    private func button(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .background(Circle().fill(.ultraThinMaterial))
        }
        .accessibilityLabel(label)
    }

    private func export() {
        guard let player, !exporting else { return }
        player.pause()
        exporting = true
        let name = current.name
        Task {
            let url = await Task.detached(priority: .userInitiated) { player.exportCurrentFrame(name: name) }.value
            exporting = false
            if let url { shared = url } else { exportFailed = true }
        }
    }
}

private struct SharedURL: Identifiable, Equatable {
    let url: URL
    var id: URL { url }
}

private struct ClipControls: View {
    @ObservedObject var player: ClipPlayer
    let exporting: Bool
    let onExport: () -> Void
    let onHTML: (ScanHTMLController.Outcome) -> Void

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Button { player.togglePlaying() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(.ultraThinMaterial))
                }
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Slider(value: Binding(get: { player.position }, set: { player.pause(); player.seek(to: $0) }),
                       in: 0...max(player.duration, 0.01))
                    .tint(NightVisionStyle.tint)
                Text(Format.duration(player.position) + " / " + Format.duration(player.duration))
                    .font(HUDStyle.font(12, .medium))
                    .foregroundColor(.white)
            }
            HStack(spacing: 10) {
                Picker("Look", selection: $player.showsColour) {
                    Text("Colour").tag(true)
                    Text("Depth").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
                Menu {
                    Button("Frame as PLY") { onExport() }
                    Menu("Animated HTML (3D viewer)") {
                        Button("Share") { onHTML(.share) }
                        Button("Preview", systemImage: "safari") { onHTML(.preview) }
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .background(Capsule().fill(.ultraThinMaterial))
                }
                .disabled(exporting)
                .opacity(exporting ? 0.4 : 1)
            }
        }
        .padding(.bottom, 6)
    }
}
