import SwiftUI
import QuartzCore

struct LockSummary {
    var name = "Object"

    var detail = ""

    var state: String?
    var crop: CGImage?

    init(lock s: TargetLockState, tracks: [Track], intel: [String: VehicleIntel], idents: [Int: TargetIdent], now: Double) {
        let policy = DisplayPolicy.current
        let track = s.linkedTrackID.flatMap { id in tracks.first { $0.id == id } }
        let info = s.linkedDisplayID.flatMap { intel[$0] }
        let ident = idents[s.id].flatMap { $0.confidence >= 0.4 ? $0 : nil }

        var parts: [String] = []
        if let car = info?.carName(policy) {
            name = car
            if let years = info?.carYears(policy) { parts.append(years) }
        } else if let ident {
            name = DisplayText.sentence(ident.label)
            if !ident.detail.isEmpty { parts.append(ident.detail.lowercased()) }
        } else if let watch = s.watchLabel, !watch.isEmpty {
            name = DisplayText.sentence(watch)
        } else if let label = s.label {
            name = DisplayText.className(label, s.category ?? .obj)
        }

        if let colour = track?.colour?.rawValue ?? info.flatMap({ $0.color.isEmpty ? nil : $0.color }) {
            parts.append(DisplayText.sentence(colour))
        }
        if s.origin == .watchlist { parts.append("Watchlist") }
        if let range = s.rangeM { parts.append(Format.distance(range, metric: Settings.isMetric)) }
        parts.append(Format.duration(now - s.startedAt))
        detail = parts.joined(separator: " · ")

        switch s.phase {
        case .locked: state = nil
        case .searching: state = "Searching…"
        case .lost: state = "Lost"
        }
        crop = s.referenceCrop ?? track?.bestCrop?.image
    }
}

struct LockCard: View {
    let model: AppModel
    @ObservedObject var intel: IntelService

    var lock: TargetLockState?

    @AppStorage(SettingsKey.followLock) private var followLock = false

    var body: some View {
        if lock != nil {
            TimelineView(.periodic(from: .now, by: HUDStyle.panelRefresh)) { _ in
                card(now: CACurrentMediaTime())
            }
        }
    }

    @ViewBuilder
    private func card(now: Double) -> some View {
        if let s = model.pipeline.targetLock.snapshot() ?? lock {
            let summary = LockSummary(lock: s, tracks: model.tracks, intel: intel.vehicles, idents: intel.targetIdents, now: now)
            HStack(spacing: 10) {
                thumbnail(summary.crop)
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(summary.detail)
                        .font(HUDStyle.font(12))
                        .foregroundColor(HUDStyle.fgDim)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if let state = summary.state {
                        Text(state)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(HUDStyle.accent)
                    }
                }
                Spacer(minLength: 4)
                Button(action: { followLock.toggle() }) {
                    Image(systemName: followLock ? "viewfinder.circle.fill" : "viewfinder.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(followLock ? .black : .white)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(followLock ? HUDStyle.lock : Color.white.opacity(0.16)))
                }
                .accessibilityLabel("Follow target")
                .accessibilityValue(followLock ? "On" : "Off")
                Button(action: { model.unlock() }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.white.opacity(0.16)))
                }
                .accessibilityLabel("Unlock target")
            }
            .padding(10)
            .frame(maxWidth: 340)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(HUDStyle.lock.opacity(0.45), lineWidth: 0.75))
            .environment(\.colorScheme, .dark)
        }
    }

    private func thumbnail(_ image: CGImage?) -> some View {
        ZStack {
            Color.white.opacity(0.1)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "scope")
                    .font(.system(size: 18))
                    .foregroundColor(HUDStyle.fgDim)
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
