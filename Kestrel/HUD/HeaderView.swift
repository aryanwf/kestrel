import SwiftUI

/// Top block: unit name, clock, context lines on the left; REC, totals, watchlist and intel status on the right.
/// Redraws at 15 Hz at most. Reads `model` without observing it, so detection updates do not re-render this view.
struct HeaderView: View {
    let model: AppModel
    let landscape: Bool
    let onSettings: () -> Void

    @EnvironmentObject var context: ContextModel
    @EnvironmentObject var intel: IntelService
    @EnvironmentObject var recorder: ScreenRecorder
    @AppStorage(SettingsKey.cleanRecording) private var cleanRecording = false
    @AppStorage(SettingsKey.unitName) private var unitName = Settings.defaultUnitName
    @AppStorage(SettingsKey.watchlist) private var watchlistJSON = "[]"

    private var unit: String { (unitName.isEmpty ? Settings.defaultUnitName : unitName).uppercased() }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if landscape {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        titleBlock
                        contextLines
                    }
                    Spacer(minLength: 12)
                    VStack(alignment: .trailing, spacing: 2) {
                        recAndTotals
                        watchlistLine
                        statusRow
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 8) {
                    titleBlock
                    Spacer(minLength: 8)
                    recAndTotals
                }
                contextLines
                HStack(spacing: 8) {
                    watchlistLine
                    Spacer(minLength: 4)
                    statusRow
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 14)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.7), Color.black.opacity(0)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: [.top, .horizontal])
                .allowsHitTesting(false)
        )
    }

    // MARK: Left

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            HUDStyle.text("KESTREL // \(unit)", size: HUDStyle.sizeTitle, weight: .bold)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            TimelineView(.periodic(from: .now, by: HUDStyle.panelRefresh)) { timeline in
                HUDStyle.text("\(context.clock(timeline.date))  LOCAL", size: HUDStyle.sizeBody + 0.5, colour: HUDStyle.fg.opacity(0.85))
                    .lineLimit(1)
            }
        }
        .allowsHitTesting(false)
    }

    private var contextLines: some View {
        VStack(alignment: .leading, spacing: 1) {
            line(context.locLine)
            line(context.envLine)
            line(context.sunLine)
            line(context.camLine)
        }
        .allowsHitTesting(false)
    }

    private func line(_ text: String) -> some View {
        HUDStyle.text(text, size: HUDStyle.sizeSmall, colour: HUDStyle.fgDim)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    // MARK: Right

    private var recAndTotals: some View {
        TimelineView(.periodic(from: .now, by: HUDStyle.panelRefresh)) { timeline in
            let t = model.totals
            let blink = Int(timeline.date.timeIntervalSinceReferenceDate * 1.5) % 2 == 0
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(HUDStyle.red)
                        .frame(width: 7, height: 7)
                        .opacity(blink ? 1 : 0.15)
                    HUDStyle.text(recLabel(at: timeline.date), size: HUDStyle.sizeTitle, weight: .bold)
                }
                if landscape {
                    HUDStyle.text("VEH \(Format.pad(t.veh))  PLATES \(Format.pad(t.plates))  SIG \(Format.pad(t.sig))  PED \(Format.pad(t.ped))")
                } else {
                    HUDStyle.text("VEH \(Format.pad(t.veh))  PLATES \(Format.pad(t.plates))")
                    HUDStyle.text("SIG \(Format.pad(t.sig))  PED \(Format.pad(t.ped))")
                }
            }
            .lineLimit(1)
        }
        .allowsHitTesting(false)
    }

    private func recLabel(at date: Date) -> String {
        guard recorder.isRecording, let start = recorder.startDate else { return "REC // LIVE" }
        let s = max(0, Int(date.timeIntervalSince(start)))
        return String(format: "REC // RECORDING %02d:%02d", s / 60, s % 60)
    }

    private var watchlistLine: some View {
        let active = intel.target.map { $0.manual ? 0 : 1 } ?? 0
        let armed = Settings.decodeWatchlist(watchlistJSON).count
        let text: String
        if active > 0 {
            text = "WATCHLIST // \(active) ACTIVE TARGET" + (active == 1 ? "" : "S")
        } else if armed == 0 {
            text = "WATCHLIST // EMPTY"
        } else {
            text = "WATCHLIST // \(armed) ARMED // NO MATCH"
        }
        return HUDStyle.text(text, size: HUDStyle.sizeSmall, colour: active > 0 ? HUDStyle.red : HUDStyle.fgDim)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .allowsHitTesting(false)
    }

    private var statusRow: some View {
        HStack(spacing: 6) {
            HUDStyle.text(intel.intelStatus, size: HUDStyle.sizeSmall, weight: .semibold,
                          colour: intel.intelStatus.hasSuffix("ONLINE") ? HUDStyle.green : HUDStyle.amber)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .allowsHitTesting(false)
            if !intel.quotaBadge.isEmpty {
                HUDStyle.text(intel.quotaBadge, size: HUDStyle.sizeSmall, weight: .semibold,
                              colour: intel.quotaFraction < 0.15 ? HUDStyle.red : (intel.quotaFraction < 0.4 ? HUDStyle.amber : HUDStyle.fgDim))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .allowsHitTesting(false)
            }
            let hidden = cleanRecording && recorder.isRecording
            if let message = recorder.message {
                HUDStyle.text(message, size: HUDStyle.sizeSmall, weight: .semibold, colour: HUDStyle.amber)
                    .lineLimit(1)
                    .allowsHitTesting(false)
            }
            // Hidden buttons stay in place so the REC button can still stop a clean recording.
            Button(action: { recorder.toggle() }) {
                Image(systemName: recorder.isRecording ? "stop.fill" : "record.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(recorder.isRecording ? HUDStyle.red : HUDStyle.fg)
                    .frame(width: 32, height: 28)
                    .background(HUDStyle.panel)
                    .overlay(Rectangle().stroke(HUDStyle.hairline, lineWidth: HUDStyle.line))
                    .opacity(hidden ? 0 : 1)
            }
            Button(action: onSettings) {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(HUDStyle.fg)
                    .frame(width: 32, height: 28)
                    .background(HUDStyle.panel)
                    .overlay(Rectangle().stroke(HUDStyle.hairline, lineWidth: HUDStyle.line))
                    .opacity(hidden ? 0 : 1)
            }
            .allowsHitTesting(!hidden)
        }
    }
}
