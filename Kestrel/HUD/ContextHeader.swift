import SwiftUI

/// Minimal top-left readout: clock plus the four context lines.
struct ContextHeader: View {
    @EnvironmentObject var context: ContextModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TimelineView(.periodic(from: .now, by: 0.05)) { timeline in
                Text(context.clock(timeline.date))
                    .foregroundColor(HUDStyle.amber)
            }
            Text(context.locLine)
            Text(context.envLine)
            Text(context.sunLine)
            Text(context.camLine)
        }
        .font(.system(size: 10, weight: .semibold, design: .monospaced))
        .foregroundColor(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.45))
        .padding(8)
        .allowsHitTesting(false)
    }
}
