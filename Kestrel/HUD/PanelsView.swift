import SwiftUI
import QuartzCore

/// Crop thumbnail. Fills the proposed width at a fixed aspect ratio.
struct CropThumb: View {
    let image: CGImage?
    var aspect: CGFloat = 1.5
    var stroke: Color = HUDStyle.hairline

    var body: some View {
        Color.black.opacity(0.45)
            .aspectRatio(aspect, contentMode: .fit)
            .overlay(
                Group {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFill()
                    }
                }
            )
            .clipped()
            .overlay(Rectangle().stroke(stroke, lineWidth: HUDStyle.line))
    }
}

// MARK: Subject

/// `WATCHLIST HIT // PRIORITY 1` (or `TARGET LOCK // MANUAL`) with crop and intel rows.
/// Reads `model` without observing it and refreshes at 15 Hz.
struct SubjectPanel: View {
    let model: AppModel
    @ObservedObject var intel: IntelService
    let landscape: Bool
    /// Only used to show and hide the panel; the live values come from `model.pipeline.targetLock`.
    var lock: TargetLockState?

    var body: some View {
        if lock != nil {
            TimelineView(.periodic(from: .now, by: HUDStyle.panelRefresh)) { _ in
                lockContent(now: CACurrentMediaTime())
            }
        } else if let target = intel.target {
            TimelineView(.periodic(from: .now, by: HUDStyle.panelRefresh)) { _ in
                content(target, now: CACurrentMediaTime())
            }
        }
    }

    private func lockContent(now: Double) -> some View {
        let s = model.pipeline.targetLock.snapshot() ?? lock
        guard let s else { return AnyView(EmptyView()) }

        let info = s.linkedDisplayID.flatMap { intel.vehicles[$0] }
        let ident = intel.targetIdents[s.id].flatMap { $0.confidence >= 0.4 ? $0 : nil }
        let name = s.watchLabel ?? s.linkedDisplayID ?? ident?.label ?? "OBJECT"

        let policy = DisplayPolicy.current
        var object = "--"
        if let info, info.passes(policy) {
            object = info.shownDisplay(policy)
        } else if let ident {
            object = ident.detail.isEmpty ? ident.label : "\(ident.label) // \(ident.detail)"
        } else if s.linkedDisplayID != nil {
            object = info?.shownDisplay(policy) ?? "ID PENDING"
        }

        let title: String
        let state: String
        var stateColour = HUDStyle.red
        switch s.phase {
        case .locked:
            title = s.origin == .watchlist ? "▲ WATCHLIST HIT // TARGET LOCK" : "▲ TARGET LOCK // MANUAL"
            state = "LOCKED // FOLLOWING"
        case .searching:
            title = "▲ TARGET // REACQUIRING"
            state = String(format: "SEARCHING // %.1fS", max(0, now - (s.searchingSince ?? now)))
            stateColour = HUDStyle.amber
        case .lost:
            title = "▲ TARGET // LOST"
            state = "LOST // TAP OR DRAW TO LOCK"
            stateColour = HUDStyle.amber
        }

        var id = s.idText
        if let linked = s.linkedDisplayID { id += " // \(linked)" }
        let range = s.rangeM.map { Format.range($0, metric: Settings.isMetric) } ?? "RNG~ --"
        let tracked = Format.track(now - s.startedAt)
        let tracker = (s.accurate ? "ACCURATE " : "FAST ") + String(format: "%.1fMS", s.trackMs)

        return AnyView(
            VStack(alignment: .leading, spacing: 5) {
                HUDStyle.text(title, size: HUDStyle.sizeSmall, weight: .bold, colour: HUDStyle.red)
                HStack(alignment: .top, spacing: 8) {
                    CropThumb(image: s.referenceCrop, aspect: 1.35, stroke: HUDStyle.red)
                        .frame(width: landscape ? 72 : 100)
                    VStack(alignment: .leading, spacing: landscape ? 1 : 2) {
                        row("TARGET", name)
                        row("ID", id)
                        row("OBJECT", object)
                        if let info, info.state == .resolved { idRows(info, policy) }
                        row("RANGE", range)
                        row("TRACKED", tracked)
                        row("STATE", state, colour: stateColour)
                        if !landscape { row("TRACKER", tracker, colour: HUDStyle.fgDim) }
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: landscape ? 330 : .infinity, alignment: .leading)
            .background(HUDStyle.redPanel)
            .overlay(Rectangle().stroke(HUDStyle.red, lineWidth: HUDStyle.line))
            .allowsHitTesting(false)
        )
    }

    private func content(_ target: IntelTarget, now: Double) -> some View {
        let track = model.tracks.first { $0.displayID == target.trackID }
        let info = intel.vehicles[target.trackID]
        let plateSeen = track.map { !$0.plates.isEmpty } ?? false

        let policy = DisplayPolicy.current
        var vehicle: String
        if let info, info.passes(policy) {
            vehicle = info.shownDisplay(policy)
        } else if !target.manual {
            vehicle = target.description.uppercased()
        } else {
            vehicle = info?.shownDisplay(policy) ?? "ID PENDING"
        }
        if let colour = track?.colour { vehicle += " // \(colour.rawValue)" }

        let plate = (plateSeen ? "PLATE // VISIBLE" : "PLATE // NONE") + (target.manual ? "" : " // MATCH")
        let tracked = track.map { "\(Format.track(now - $0.firstSeen))  READS \(Format.pad($0.hits))" } ?? "--:--.-"

        let status: String
        var statusColour = HUDStyle.red
        if track == nil {
            status = "LOST // SEARCHING"
            statusColour = HUDStyle.amber
        } else if track?.isCoasting == true {
            status = "COASTING // PREDICTED"
            statusColour = HUDStyle.amber
        } else {
            status = target.manual ? "LOCKED // FOLLOWING" : "ACTIVE // FOLLOWING"
        }

        return VStack(alignment: .leading, spacing: 5) {
            HUDStyle.text(target.manual ? "▲ TARGET LOCK // MANUAL" : "▲ WATCHLIST HIT // PRIORITY 1",
                          size: HUDStyle.sizeSmall, weight: .bold, colour: HUDStyle.red)
            HStack(alignment: .top, spacing: 8) {
                CropThumb(image: track?.bestCrop?.image, aspect: 1.35, stroke: HUDStyle.red)
                    .frame(width: landscape ? 72 : 100)
                VStack(alignment: .leading, spacing: landscape ? 1 : 2) {
                    if target.manual {
                        row("TRACK", target.trackID)
                    } else {
                        row("SUBJECT", target.label)
                    }
                    row("VEHICLE", vehicle)
                    if let info, info.state == .resolved { idRows(info, policy) }
                    row("PLATE", plate)
                    row("TRACKED", tracked)
                    row("STATUS", status, colour: statusColour)
                }
            }
        }
        .padding(6)
        .frame(maxWidth: landscape ? 330 : .infinity, alignment: .leading)
        .background(HUDStyle.redPanel)
        .overlay(Rectangle().stroke(HUDStyle.red, lineWidth: HUDStyle.line))
        .allowsHitTesting(false)
    }

    /// Confidence and the vehicle ID detail lines (generation, spec, alternative).
    @ViewBuilder
    private func idRows(_ info: VehicleIntel, _ policy: DisplayPolicy) -> some View {
        if info.passes(policy) {
            row("ID CONF", String(format: "%.2f // %d SRC", info.confidence, max(info.agreeing, 1)),
                colour: info.confirmed ? HUDStyle.green : HUDStyle.fg)
        }
        ForEach(Array(info.shownDetailLines(policy).enumerated()), id: \.offset) { item in
            row(item.offset == 0 ? "SPEC" : "", item.element, colour: item.element.hasPrefix("ALT") ? HUDStyle.amber : HUDStyle.fg)
        }
    }

    private func row(_ key: String, _ value: String, colour: Color = HUDStyle.fg) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            HUDStyle.text(key, size: HUDStyle.sizeSmall, colour: HUDStyle.fgDim)
                .frame(width: 50, alignment: .leading)
            HUDStyle.text(value, size: HUDStyle.sizeSmall, weight: .semibold, colour: colour)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
    }
}

// MARK: Recent reads

struct RecentReadsPanel: View {
    @ObservedObject var reads: ReadsLog
    let landscape: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                HUDStyle.text("RECENT READS", size: HUDStyle.sizeSmall, weight: .bold)
                Spacer(minLength: 6)
                HUDStyle.text("READS LOGGED \(Format.pad(reads.logged))", size: HUDStyle.sizeTiny, colour: HUDStyle.fgDim)
            }
            .lineLimit(1)
            HStack(alignment: .top, spacing: 6) {
                ForEach(0..<ReadsLog.capacity, id: \.self) { index in
                    cell(index < reads.recent.count ? reads.recent[index] : nil)
                        .frame(maxWidth: landscape ? 78 : .infinity)
                }
            }
        }
        .padding(6)
        .background(HUDStyle.panel)
        .overlay(Rectangle().stroke(HUDStyle.hairline, lineWidth: HUDStyle.line))
        .allowsHitTesting(false)
    }

    private func cell(_ entry: ReadEntry?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            CropThumb(image: entry?.image, aspect: landscape ? 1.9 : 1.5, stroke: Color.white.opacity(0.55))
            HUDStyle.text(entry.map { "READ \(Format.pad($0.number, 4)) // \($0.time)" } ?? "READ ---- // --:--:--",
                          size: HUDStyle.sizeTiny, weight: .semibold, colour: entry == nil ? HUDStyle.fgFaint : HUDStyle.fg)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            HUDStyle.text(entry?.label ?? "--", size: HUDStyle.sizeTiny, colour: HUDStyle.fgDim)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let entry {
                HUDStyle.text(entry.plateSeen ? "PLATE // SEEN" : "PLATE // NONE", size: HUDStyle.sizeTiny,
                              colour: entry.plateSeen ? HUDStyle.amber : HUDStyle.fgFaint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } else {
                HUDStyle.text("--", size: HUDStyle.sizeTiny, colour: HUDStyle.fgFaint)
            }
        }
    }
}

// MARK: Footer

/// `LPR DETECT // VEH 7 PLATE 4 SIG 9 PED 5  F0179` plus pipeline mode, inference time, fps and session timer.
struct FooterView: View {
    let model: AppModel
    let landscape: Bool

    private static let sessionStart = CACurrentMediaTime()

    var body: some View {
        TimelineView(.periodic(from: .now, by: HUDStyle.panelRefresh)) { _ in
            let tracks = model.tracks
            let veh = tracks.filter { $0.category == .veh }
            let plates = veh.filter { !$0.plates.isEmpty }.count
            let sig = tracks.filter { $0.category == .sig }.count
            let ped = tracks.filter { $0.category == .ped }.count
            let obj = tracks.filter { $0.category == .obj }.count
            let left = "LPR DETECT // VEH \(veh.count) PLATE \(plates) SIG \(sig) PED \(ped) OBJ \(obj)  F\(Format.pad(model.frameIndex, 4))"
            let right = "\(model.pipelineMode)  INF \(String(format: "%.1f", model.inferenceMs))MS  \(Int(model.fps.rounded()))FPS  \(Format.hms(CACurrentMediaTime() - Self.sessionStart))"

            VStack(alignment: .leading, spacing: 1) {
                if landscape {
                    HStack(spacing: 12) {
                        HUDStyle.text(left, size: HUDStyle.sizeSmall)
                        Spacer(minLength: 8)
                        HUDStyle.text(right, size: HUDStyle.sizeSmall, colour: HUDStyle.fgDim)
                    }
                } else {
                    HUDStyle.text(left, size: HUDStyle.sizeSmall)
                    HUDStyle.text(right, size: HUDStyle.sizeSmall, colour: HUDStyle.fgDim)
                }
                if Settings.trackerDebug {
                    let t = model.trackerInfo
                    let cmc = String(format: "TRK %d (+%d T, %d L)  CMC %+.1f,%+.1f S%+.1f%%  %@%@ G%.2f  VIS %.1fMS",
                                     t.confirmed, t.tentative, t.lost, t.cmcDX, t.cmcDY, t.cmcScale * 100,
                                     t.gyroOK ? "GYRO " : "NOGYRO ", t.visualOK ? "IMG" : "NOIMG", t.gyroGain, t.visualMs)
                    HUDStyle.text(cmc, size: HUDStyle.sizeTiny, colour: HUDStyle.amber)
                }
                if Settings.trackerDebug || Settings.perfDebug {
                    HUDStyle.text(PerfStats.shared.line(profile: Settings.perfProfile.title, mode: model.pipelineMode,
                                                        fps: model.fps, thermal: ProcessInfo.processInfo.thermalState),
                                  size: HUDStyle.sizeTiny, colour: HUDStyle.amber)
                }
                if let status = model.plateStatus {
                    HUDStyle.text("PLATE MODEL // \(status)", size: HUDStyle.sizeTiny, colour: HUDStyle.amber)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .allowsHitTesting(false)
    }
}
