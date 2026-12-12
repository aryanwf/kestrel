import SwiftUI

struct ScanLibraryView: View {
    @ObservedObject private var store = ScanStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var renaming: ScanRecord?
    @State private var draftName = ""
    @StateObject private var html = ScanHTMLController()

    var body: some View {
        NavigationStack {
            Group {
                if store.records.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "cube.transparent")
                            .font(.system(size: 34, weight: .light))
                            .foregroundColor(NightVisionStyle.tint)
                        Text("No scans yet")
                            .font(.system(size: 16, weight: .semibold))
                        Text("Turn on night vision. Tap Scan for a 3D model, or Record for a 3D clip.")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                    }
                } else {
                    List {
                        ForEach(store.records) { record in
                            NavigationLink(value: record) { row(record) }
                                .contextMenu {
                                    htmlMenu(record)
                                    Button("Rename", systemImage: "pencil") {
                                        draftName = record.name
                                        renaming = record
                                    }
                                    Button("Delete", systemImage: "trash", role: .destructive) { store.delete(record) }
                                }
                        }
                        .onDelete { offsets in
                            for index in offsets { store.delete(store.records[index]) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Scans")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: ScanRecord.self) { record in
                if record.kind == .clip {
                    ClipPlayerView(record: record)
                } else {
                    ScanViewerView(record: record)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert("Rename scan", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $draftName)
                Button("Save") {
                    if let renaming { store.rename(renaming, to: draftName) }
                    renaming = nil
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
        }
        .environment(\.colorScheme, .dark)
        .scanHTMLPresentation(html)
    }

    @ViewBuilder
    private func htmlMenu(_ record: ScanRecord) -> some View {
        Menu("Export as HTML", systemImage: "globe") {
            if record.kind == .model {
                ForEach(ScanHTMLDetail.allCases) { detail in
                    Button(detail.title) { html.exportModel(record, detail: detail, outcome: .share) }
                }
                Divider()
                Button("Preview", systemImage: "safari") { html.exportModel(record, detail: .standard, outcome: .preview) }
            } else {
                Button("Share animated viewer") { html.exportClip(record, outcome: .share) }
                Divider()
                Button("Preview", systemImage: "safari") { html.exportClip(record, outcome: .preview) }
            }
        }
    }

    private func row(_ record: ScanRecord) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.08))
                if let image = store.thumbnail(for: record) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "cube").foregroundColor(HUDStyle.fgDim)
                }
            }
            .frame(width: 58, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(record.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text(detail(record))
                    .font(HUDStyle.font(11, .regular))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }

    private func detail(_ record: ScanRecord) -> String {
        let date = record.date.formatted(date: .abbreviated, time: .shortened)
        let size = ByteCountFormatter.string(fromByteCount: Int64(record.bytes), countStyle: .file)
        let kind = record.kind == .model ? "\(record.triangleCount / 1000)k triangles" : "3D clip " + Format.duration(record.duration)
        return [date, kind, size].joined(separator: " \u{00B7} ")
    }
}
