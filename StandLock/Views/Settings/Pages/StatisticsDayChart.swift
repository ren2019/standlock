import StandLockCore
import SwiftUI

struct StatisticsDayChart: View {
    @Environment(\.locale) private var locale
    let day: StatisticsTimeline.Day
    let displayAllDay: Bool

    var body: some View {
        let axis = StatisticsClockAxis(segments: day.segments, displayAllDay: displayAllDay)
        let tracks: [(LocalizedStringKey, [StatisticsTimeline.Kind])] = [
            ("Work phases", [.work]),
            ("Rest", [.observedRest, .inferredRest]),
            ("Pending confirmation", [.pending]),
        ]
        VStack(alignment: .leading, spacing: 5) {
            Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 4) {
                ForEach(tracks.indices, id: \.self) { index in
                    GridRow {
                        Text(tracks[index].0).font(.caption2)
                        track(axis: axis, kinds: tracks[index].1)
                    }
                }
                GridRow {
                    Color.clear.frame(height: 10).gridCellUnsizedAxes(.horizontal)
                    HStack {
                        Text(StatisticsClockAxis.clock(axis.start))
                        Spacer()
                        Text(StatisticsClockAxis.clock(axis.end))
                    }
                    .font(.caption2.monospacedDigit())
                }
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Day timeline"))
            .accessibilityChildren {
                ForEach(Array(day.segments.enumerated()), id: \.offset) { _, segment in
                    let seconds = StatisticsView.restTime(segment.time.interval.duration, locale: locale)
                    Text(StatisticsChartColor.label(segment.kind))
                        .accessibilityValue(Text("\(StatisticsClockAxis.range(segment.time)), \(seconds)"))
                }
            }
            if day.segments.isEmpty {
                Text("No intervals to plot this day")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            StatisticsClockTransitionNote(days: [day])
        }
    }

    private func track(axis: StatisticsClockAxis, kinds: [StatisticsTimeline.Kind]) -> some View {
        Canvas { context, size in
            let track = CGRect(origin: .zero, size: size)
            context.fill(Path(roundedRect: track, cornerRadius: 3), with: .color(.secondary.opacity(0.10)))
            if let transition = day.clockTransition {
                StatisticsChartMark.drawClockChange(transition, in: context, track: track, axis: axis, vertical: false)
            }
            for segment in day.segments where kinds.contains(segment.kind) {
                StatisticsChartMark.draw(segment, in: context, track: track, axis: axis,
                                         transition: day.clockTransition, vertical: false)
            }
        }
        .frame(height: 15)
    }
}
