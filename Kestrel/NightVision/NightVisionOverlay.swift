import SwiftUI

enum NightVisionStyle {
    static let tint = Color(red: 0.36, green: 0.86, blue: 1.0)
}

struct NightVisionOverlay: View {
    @ObservedObject var night: NightVisionModel
    let tracks: [Track]
    let frameSize: CGSize

    private static let labelLight: Float = 0.12

    var body: some View {
        ZStack {
            GeometryReader { geo in
                ZStack {
                    if night.isActive {
                        ForEach(night.clusters) { cluster in
                            chip(for: cluster, in: geo.size)
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .allowsHitTesting(false)

            VStack(spacing: 8) {
                Spacer(minLength: 0)
                if night.suggesting { suggestion }
                if night.isActive { status }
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
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let lost = night.secondsSinceDepth > 1.5
            VStack(spacing: 6) {
                Text(statusText(lost: lost))
                    .font(HUDStyle.font(13, .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().fill(.ultraThinMaterial))
                if let hint = hintText(lost: lost) {
                    Text(hint)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(HUDStyle.fgDim)
                        .shadow(color: .black.opacity(0.6), radius: 3)
                }
            }
        }
        .allowsHitTesting(false)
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
        guard night.nearest == nil || night.validFraction < 0.02 else { return nil }
        let metres = Double(sensor.usefulRangeMetres)
        let range = Settings.isMetric ? "\(Int(metres.rounded())) m" : "\(Int((metres * 3.28084).rounded())) ft"
        return "Move closer: depth works up to about \(range)"
    }

    private func chip(for cluster: ProjectedCluster, in size: CGSize) -> some View {
        let rect = CGRect(x: cluster.rect.minX * size.width, y: cluster.rect.minY * size.height,
                          width: cluster.rect.width * size.width, height: cluster.rect.height * size.height)
        var text = Format.distance(Double(cluster.depth), metric: Settings.isMetric)
        if let name = label(for: rect, in: size) { text = name + " · " + text }
        let x = min(max(rect.midX, 56), size.width - 56)
        let y = min(max(rect.minY - 16, 70), size.height - 70)
        return Text(text)
            .font(HUDStyle.font(12, .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule().fill(.ultraThinMaterial))
            .position(x: x, y: y)
    }

    private func label(for rect: CGRect, in size: CGSize) -> String? {
        guard night.ambientLight > Self.labelLight, rect.width > 0, rect.height > 0 else { return nil }
        var best: (track: Track, ratio: CGFloat)?
        for track in tracks {
            let trackRect = HUDGeometry.viewRect(track.rect, viewSize: size, frameSize: frameSize)
            let overlap = rect.intersection(trackRect)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let smaller = min(rect.width * rect.height, trackRect.width * trackRect.height)
            let ratio = overlap.width * overlap.height / max(smaller, 1)
            if ratio > 0.4, ratio > (best?.ratio ?? 0) { best = (track, ratio) }
        }
        guard let track = best?.track else { return nil }
        return DisplayText.className(track.label, track.category)
    }
}

struct NightVisionSettingsSection: View {
    @AppStorage(NightVisionKey.nightDensity) private var density = NightDensity.medium.rawValue
    @AppStorage(NightVisionKey.nightPalette) private var palette = NightPalette.aurora.rawValue
    @AppStorage(NightVisionKey.nightAutoSuggest) private var autoSuggest = true

    var body: some View {
        Section {
            Picker("Particle density", selection: $density) {
                ForEach(NightDensity.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            Picker("Colours", selection: $palette) {
                ForEach(NightPalette.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            Toggle("Suggest it when the scene is very dark", isOn: $autoSuggest)
        } header: {
            Text("Night vision")
        } footer: {
            Text("Tap the moon to start. It appears on the front camera, and on the rear camera of phones with a LiDAR scanner. Night vision draws the depth from the TrueDepth or LiDAR sensor, which sees with infrared and works in total darkness. TrueDepth reaches about 3 m and LiDAR about 5 m. Lower density runs cooler and is used automatically when the phone heats up.")
        }
    }
}
