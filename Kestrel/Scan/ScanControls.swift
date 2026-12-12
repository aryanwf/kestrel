import SwiftUI

struct ScanControls: View {
    @ObservedObject var scan: ScanSession
    let position: CameraPosition
    @State private var showLibrary = false
    @ObservedObject private var store = ScanStore.shared

    var body: some View {
        VStack(spacing: 10) {
            messages
            HStack(spacing: 28) {
                libraryButton
                scanButton
                trailing
            }
        }
        .environment(\.colorScheme, .dark)
        .sheet(isPresented: $showLibrary) { ScanLibraryView() }
        .sheet(item: $scan.finished) { record in ScanViewerView(record: record) }
        .animation(.easeInOut(duration: 0.2), value: scan.phase)
        .animation(.easeInOut(duration: 0.2), value: scan.tracking)
    }

    @ViewBuilder
    private var messages: some View {
        if let failure = scan.failure {
            note(failure, colour: HUDStyle.amber)
        } else if scan.phase == .scanning {
            if let hint = scan.startHint {
                note(hint, colour: HUDStyle.fgDim)
            } else if let notice = scan.notice {
                note(notice, colour: HUDStyle.fgDim)
            }
            Text(scan.guidance)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(scan.tracking ? .white : HUDStyle.amber)
                .shadow(color: .black.opacity(0.6), radius: 3)
        } else if scan.phase == .finishing {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("Building the model")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(Capsule().fill(.ultraThinMaterial))
        }
    }

    private func note(_ text: String, colour: Color) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(colour)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(.ultraThinMaterial))
            .padding(.horizontal, 24)
    }

    private var libraryButton: some View {
        Button { showLibrary = true } label: {
            ZStack {
                Circle().fill(.ultraThinMaterial)
                if let latest = store.records.first, let image = store.thumbnail(for: latest) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .clipShape(Circle())
                } else {
                    Image(systemName: "cube")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(HUDStyle.fg)
                }
            }
            .frame(width: 44, height: 44)
            .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
        }
        .accessibilityLabel("Scans")
        .opacity(scan.phase == .idle ? 1 : 0.3)
        .disabled(scan.phase != .idle)
    }

    private var scanButton: some View {
        Button {
            if scan.phase == .scanning { scan.stop() } else { scan.start(position: position) }
        } label: {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 3).frame(width: 64, height: 64)
                if scan.phase == .scanning {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(HUDStyle.red)
                        .frame(width: 26, height: 26)
                } else {
                    Circle()
                        .fill(NightVisionStyle.tint)
                        .frame(width: 52, height: 52)
                        .overlay(
                            Image(systemName: "cube.transparent")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundColor(.black.opacity(0.75))
                        )
                }
            }
            .frame(width: 70, height: 70)
        }
        .accessibilityLabel(scan.phase == .scanning ? "Stop scan" : "Scan")
        .disabled(scan.phase == .finishing || !scan.isSupported)
    }

    @ViewBuilder
    private var trailing: some View {
        if scan.phase == .scanning {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(Format.duration(scan.elapsed))
                    .font(HUDStyle.font(13, .medium))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
            }
        } else {
            Button { scan.preset = scan.preset.next } label: {
                VStack(spacing: 1) {
                    Text(Format.distance(Double(scan.preset.size), metric: Settings.isMetric))
                        .font(HUDStyle.font(13, .semibold))
                    Text(scan.preset.title)
                        .font(.system(size: 9, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .foregroundColor(HUDStyle.fg)
                .frame(width: 58, height: 44)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.ultraThinMaterial))
            }
            .accessibilityLabel("Scan size, \(scan.preset.title)")
            .opacity(scan.phase == .idle ? 1 : 0.3)
            .disabled(scan.phase != .idle)
        }
    }
}

struct ScanStatusPill: View {
    @ObservedObject var scan: ScanSession

    var body: some View {
        var text = "Scanning \u{00B7} \(scan.coverage)% coverage"
        if let distance = scan.distance {
            text += " \u{00B7} " + Format.distance(Double(distance), metric: Settings.isMetric)
        }
        return Text(text)
            .font(HUDStyle.font(13, .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Capsule().fill(.ultraThinMaterial))
    }
}

struct ScanRing: View {
    @ObservedObject var scan: ScanSession

    var body: some View {
        GeometryReader { geo in
            let diameter = min(geo.size.width, geo.size.height) * 0.86
            let count = scan.segments.count
            ZStack {
                ForEach(0..<count, id: \.self) { index in
                    Circle()
                        .trim(from: (Double(index) + 0.12) / Double(count), to: (Double(index) + 0.88) / Double(count))
                        .stroke(scan.segments[index] ? NightVisionStyle.tint : Color.white.opacity(0.16),
                                style: StrokeStyle(lineWidth: 4, lineCap: .round))
                }
            }
            .rotationEffect(.degrees(90 - 180 / Double(count)))
            .frame(width: diameter, height: diameter)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
            .animation(.easeOut(duration: 0.25), value: scan.segments)
        }
        .allowsHitTesting(false)
    }
}
