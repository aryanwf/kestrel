import SwiftUI

enum NightVisionStyle {
    static let tint = Color(red: 0.36, green: 0.86, blue: 1.0)
}

struct NightVisionOverlay: View {
    @ObservedObject var night: NightVisionModel
    @ObservedObject private var scan: ScanSession
    @AppStorage(NightVisionKey.nightStabilised) private var stabilised = false
    let tracks: [Track]
    let frameSize: CGSize

    init(night: NightVisionModel, tracks: [Track], frameSize: CGSize) {
        self.night = night
        self.tracks = tracks
        self.frameSize = frameSize
        _scan = ObservedObject(wrappedValue: night.scan)
    }

    private static let labelLight: Float = 0.15
    private static let labelConfidence: Float = 0.6
    private static let labelOverlap: CGFloat = 0.4
    private static let maximumChips = 3
    private static let chipHeight: CGFloat = 24
    private static let topBarClearance: CGFloat = 125
    private static let statusClearance: CGFloat = 200

    var body: some View {
        ZStack {
            GeometryReader { geo in
                ZStack {
                    if night.isActive, scan.phase == .idle {
                        ForEach(chips(in: geo.size, insets: geo.safeAreaInsets)) { chip in
                            chipView(chip)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            if scan.phase == .scanning {
                ScanRing(scan: scan)
                    .ignoresSafeArea()
            }

            VStack(spacing: 12) {
                Spacer(minLength: 0)
                if night.suggesting { suggestion }
                if night.isActive, scan.isSupported {
                    ScanControls(scan: scan, position: night.source.position)
                }
                if night.isActive {
                    if scan.phase == .scanning { ScanStatusPill(scan: scan) } else { status }
                }
            }
            .padding(.bottom, 30)
        }
        .environment(\.colorScheme, .dark)
        .animation(.easeInOut(duration: 0.2), value: night.suggesting)
    }

    private var suggestion: some View {
        HStack(spacing: 10) {
            Image(systemName: "moon.stars.fill")
                .foregroundColor(NightVisionStyle.tint)
            Button(action: night.acceptSuggestion) {
                Text("It's dark. Turn on night vision")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white)
            }
            Button(action: night.dismissSuggestion) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(HUDStyle.fgDim)
                    .frame(width: 24, height: 24)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 36)
        .background(Capsule().fill(.ultraThinMaterial))
    }

    private var status: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Text(statusText(lost: night.secondsSinceDepth > 1.5))
                        .font(HUDStyle.font(13, .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(Capsule().fill(.ultraThinMaterial))
                }
                .allowsHitTesting(false)
                Button {
                    NightVisionSettings.rotateOneTurn(for: night.source.position)
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(NightVisionStyle.tint)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(.ultraThinMaterial))
                }
                .accessibilityLabel("Rotate night vision")
                Button { stabilised.toggle() } label: {
                    Image(systemName: stabilised ? "sparkles" : "sparkle")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(stabilised ? NightVisionStyle.tint : HUDStyle.fg)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(.ultraThinMaterial))
                }
                .accessibilityLabel(stabilised ? "Turn off stabilised view" : "Turn on stabilised view")
            }
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                if let hint = hintText(lost: night.secondsSinceDepth > 1.5) {
                    Text(hint)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(HUDStyle.fgDim)
                        .shadow(color: .black.opacity(0.6), radius: 3)
                }
            }
            .allowsHitTesting(false)
        }
    }

    private func statusText(lost: Bool) -> String {
        if night.rendererFailed { return "Night vision could not start" }
        if lost { return "Night vision · Depth unavailable" }
        var text = "Night vision · \(night.source.sensor.title)"
        if let nearest = night.nearest, night.validFraction >= 0.02 {
            text += " · " + Format.distance(Double(nearest), metric: Settings.isMetric)
        }
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            text += " · Reduced detail"
        }
        return text
    }

    private func hintText(lost: Bool) -> String? {
        let sensor = night.source.sensor
        if lost { return sensor.coveredHint }
        guard night.validFraction < 0.02 else { return nil }
        let metres = Double(sensor.usefulRangeMetres)
        let range = Settings.isMetric ? "\(Int(metres.rounded())) m" : "\(Int((metres * 3.28084).rounded())) ft"
        return "Move closer: depth works up to about \(range)"
    }

    private struct Chip: Identifiable {
        let id: Int
        let text: String
        let frame: CGRect
    }

    private func chips(in size: CGSize, insets: EdgeInsets) -> [Chip] {
        let topLimit = max(insets.top + 72, Self.topBarClearance)
        let bottomLimit = size.height - insets.bottom - Self.statusClearance
        var placed: [CGRect] = []
        var result: [Chip] = []
        for cluster in night.clusters.sorted(by: { $0.depth < $1.depth }) {
            guard result.count < Self.maximumChips else { break }
            let rect = CGRect(x: cluster.rect.minX * size.width, y: cluster.rect.minY * size.height,
                              width: cluster.rect.width * size.width, height: cluster.rect.height * size.height)
            guard rect.width >= 24, rect.height >= 24, rect.midX > 16, rect.midX < size.width - 16 else { continue }
            var text = Format.distance(Double(cluster.depth), metric: Settings.isMetric)
            if let name = label(for: cluster) { text = name + " · " + text }
            let width = CGFloat(text.count) * 7.4 + 22
            var y = rect.minY - 18
            if y - Self.chipHeight / 2 < topLimit { y = rect.minY + 18 }
            if y - Self.chipHeight / 2 < topLimit { y = topLimit + Self.chipHeight / 2 }
            guard y <= rect.maxY - 8, y + Self.chipHeight / 2 <= bottomLimit else { continue }
            let x = min(max(rect.midX, width / 2 + 8), size.width - width / 2 - 8)
            let frame = CGRect(x: x - width / 2, y: y - Self.chipHeight / 2, width: width, height: Self.chipHeight)
            guard !placed.contains(where: { $0.insetBy(dx: -6, dy: -6).intersects(frame) }) else { continue }
            placed.append(frame)
            result.append(Chip(id: cluster.id, text: text, frame: frame))
        }
        return result
    }

    private func chipView(_ chip: Chip) -> some View {
        Text(chip.text)
            .font(HUDStyle.font(12, .medium))
            .foregroundColor(.white)
            .lineLimit(1)
            .frame(width: chip.frame.width, height: chip.frame.height)
            .background(Capsule().fill(.ultraThinMaterial))
            .position(x: chip.frame.midX, y: chip.frame.midY)
    }

    private func label(for cluster: ProjectedCluster) -> String? {
        guard night.ambientLight > Self.labelLight, cluster.imageRect.width > 0, cluster.imageRect.height > 0 else { return nil }
        var best: (track: Track, overlap: CGFloat)?
        for track in tracks where track.misses == 0 && track.confidence >= Self.labelConfidence {
            let trackRect = track.rect
            let intersection = cluster.imageRect.intersection(trackRect)
            guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { continue }
            let shared = intersection.width * intersection.height
            let union = cluster.imageRect.width * cluster.imageRect.height + trackRect.width * trackRect.height - shared
            let overlap = shared / max(union, 0.000001)
            if overlap >= Self.labelOverlap, overlap > (best?.overlap ?? 0) { best = (track, overlap) }
        }
        guard let track = best?.track else { return nil }
        return DisplayText.className(track.label, track.category)
    }
}

struct NightVisionSettingsSection: View {
    @AppStorage(NightVisionKey.nightStyle) private var style = NightStyle.clean.rawValue
    @AppStorage(NightVisionKey.nightMirrorFront) private var mirrorFront = true
    @AppStorage(NightVisionKey.nightDensity) private var density = NightDensity.medium.rawValue
    @AppStorage(NightVisionKey.nightPalette) private var palette = NightPalette.aurora.rawValue
    @AppStorage(NightVisionKey.nightAutoSuggest) private var autoSuggest = true
    @AppStorage(NightVisionKey.nightStabilised) private var stabilised = false

    var body: some View {
        Section {
            Picker("Style", selection: $style) {
                ForEach(NightStyle.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            Picker("Density", selection: $density) {
                ForEach(NightDensity.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            Picker("Colours", selection: $palette) {
                ForEach(NightPalette.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            if NightVisionSupport.installed.contains(.trueDepth) {
                Toggle("Mirror front camera", isOn: $mirrorFront)
            }
            ForEach(NightVisionSupport.installed, id: \.rawValue) { sensor in
                NightVisionOrientationRows(position: sensor == .trueDepth ? .front : .back)
            }
            Toggle("Stabilised view", isOn: $stabilised)
            Toggle("Suggest it when the scene is very dark", isOn: $autoSuggest)
        } header: {
            Text("Night vision")
        } footer: {
            Text("Tap the moon to start. It appears on the front camera, and on the rear camera of phones with a LiDAR scanner. Night vision draws the depth from the TrueDepth or LiDAR sensor, which sees with infrared and works in total darkness. Clean dots shows one crisp dot per depth sample. Magic dust is the glowing particle look. TrueDepth reaches about 3 m and LiDAR about 5 m. Lower density runs cooler and is used automatically when the phone heats up. Mirror front camera shows the front view like a mirror; the rear camera is never mirrored. Stabilised view blends depth over time so still surfaces look smoother and denser; it covers the first 1.5 m on Clean dots. Detection pauses in the dark and runs slowly when there is light.")
        }
    }
}

private struct NightVisionOrientationRows: View {
    let position: CameraPosition
    @AppStorage private var turns: Int
    @AppStorage private var flipped: Bool

    init(position: CameraPosition) {
        self.position = position
        _turns = AppStorage(wrappedValue: 0, NightVisionKey.extraRotation(position))
        _flipped = AppStorage(wrappedValue: false, NightVisionKey.extraFlip(position))
    }

    private var name: String { position == .front ? "Front" : "Rear" }

    var body: some View {
        Button {
            turns = (turns + 1) % 4
        } label: {
            LabeledContent("Orientation \u{2013} \(name) \u{2013} Rotate", value: "\(turns * 90)\u{00B0}")
        }
        .foregroundColor(.primary)
        Toggle("Orientation \u{2013} \(name) \u{2013} Flip horizontally", isOn: $flipped)
        Button("Orientation \u{2013} \(name) \u{2013} Reset") {
            NightVisionSettings.resetOrientation(for: position)
        }
        .disabled(turns == 0 && !flipped)
    }
}
