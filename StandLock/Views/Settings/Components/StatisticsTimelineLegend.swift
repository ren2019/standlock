import StandLockCore
import SwiftUI

struct StatisticsTimelineLegend: View {
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 122), alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach([StatisticsTimeline.Kind.work, .observedRest, .inferredRest, .pending], id: \.self) { kind in
                HStack(spacing: 6) {
                    StatisticsTimelineSwatch(kind: kind)
                    Text(StatisticsChartColor.label(kind)).font(.caption2)
                }
            }
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(.secondary.opacity(0.35))
                    .frame(width: 15, height: 10)
                    .accessibilityHidden(true)
                Text("No evidence").font(.caption2)
            }
        }
        .foregroundStyle(.secondary)
    }
}
