import SwiftUI

struct ScanControls: View {
    @ObservedObject var scan: ScanSession
    let position: CameraPosition
    @State private var showLibrary = false
    @State private var copiedLog = false
    @ObservedObject private var store = ScanStore.shared

    var body: some View {
        VStack(spacing: 10) {
            messages
            utilityRow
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
            if let loop = scan.loopClosed {
                note(loop, colour: NightVisionStyle.tint)
            } else if let hint = scan.startHint {
                note(hint, colour: HUDStyle.fgDim)
            } else if let notice = scan.notice {
                note(notice, colour: HUDStyle.fgDim)
            }
            Text(scan.guidance)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(scan.needsAttention ? HUDStyle.amber : .white)
                .shadow(color: .black.opacity(0.6), radius: 3)
        } else if scan.phase == .finishing {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text(scan.textureProgress.map { "Building texture\u{2026} \(Int(($0 * 100).rounded()))%" } ?? scan.finishingNote ?? "Building the model")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(Capsule().fill(.ultraThinMaterial))
        }
    }

    @ViewBuilder
    private var utilityRow: some View {
        if scan.phase != .finishing {
            HStack(spacing: 8) {
                if scan.phase == .idle { modeButton }
                if scan.logCount > 0 { copyLogButton }
            }
        }
    }

    private var modeButton: some View {
        let mode = scan.effectiveMode(for: position)
        return Button { scan.cycleMode(for: position) } label: {
            HStack(spacing: 6) {
                Image(systemName: mode.symbol)
                    .font(.system(size: 12, weight: .semibold))
                Text(mode.title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(HUDStyle.fg)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Capsule().fill(.ultraThinMaterial))
        }
        .accessibilityLabel("Scan mode, \(mode.title)")
    }

    private var copyLogButton: some View {
        Button {
            scan.copyLog()
            copiedLog = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedLog = false }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: copiedLog ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12, weight: .semibold))
                Text(copiedLog ? "Copied" : "Copy scan log")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(HUDStyle.fg)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Capsule().fill(.ultraThinMaterial))
        }
        .accessibilityLabel("Copy scan log")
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
                            Image(systemName: "viewfinder")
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
        if scan.isHeadScan {
            HeadCoverageRing(scan: scan)
        } else {
            SegmentRing(scan: scan)
        }
    }
}

struct HeadCoverageRing: View {
    @ObservedObject var scan: ScanSession

    private static let rowScale: [CGFloat] = [0.88, 0.94, 0.82]
    private static let arrowGap: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let base = min(geo.size.width, geo.size.height)
            let centre = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let mirrored = scan.previewMirrored
            ZStack {
                ForEach(0..<HeadCoverage.rows, id: \.self) { row in
                    ForEach(0..<HeadCoverage.columns, id: \.self) { column in
                        let screen = screenIndex(column, mirrored: mirrored)
                        let filled = scan.bins[row * HeadCoverage.columns + column]
                        Circle()
                            .trim(from: arc(screen, 0.12), to: arc(screen, 0.88))
                            .stroke(filled ? NightVisionStyle.tint : Color.white.opacity(0.16),
                                    style: StrokeStyle(lineWidth: row == 1 ? 5 : 3, lineCap: .round))
                            .frame(width: base * Self.rowScale[row], height: base * Self.rowScale[row])
                            .position(centre)
                    }
                }
                if let target = scan.target, scan.faceVisible {
                    arrow(for: target, base: base, centre: centre, mirrored: mirrored)
                }
            }
            .animation(.easeOut(duration: 0.25), value: scan.bins)
        }
        .allowsHitTesting(false)
    }

    private func screenIndex(_ column: Int, mirrored: Bool) -> Int {
        mirrored ? column : HeadCoverage.columns - 1 - column
    }

    private func arc(_ screen: Int, _ fraction: Double) -> CGFloat {
        CGFloat(0.5 + (Double(screen) + fraction) / Double(HeadCoverage.columns * 2))
    }

    private func arrow(for target: HeadCoverage.Target, base: CGFloat, centre: CGPoint, mirrored: Bool) -> some View {
        let row = target.bin / HeadCoverage.columns
        let column = target.bin % HeadCoverage.columns
        let screen = screenIndex(column, mirrored: mirrored)
        let angle = Double(arc(screen, 0.5)) * 2 * .pi
        let radius = base * Self.rowScale[row] / 2 + Self.arrowGap
        let symbol: String
        switch target.direction {
        case .left: symbol = mirrored ? "arrow.left" : "arrow.right"
        case .right: symbol = mirrored ? "arrow.right" : "arrow.left"
        case .up: symbol = "arrow.up"
        case .down: symbol = "arrow.down"
        }
        return Image(systemName: symbol)
            .font(.system(size: 18, weight: .bold))
            .foregroundColor(HUDStyle.amber)
            .shadow(color: .black.opacity(0.6), radius: 3)
            .position(x: centre.x + radius * CGFloat(cos(angle)), y: centre.y + radius * CGFloat(sin(angle)))
    }
}

struct SegmentRing: View {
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
