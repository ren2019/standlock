import StandLockCore
import SwiftUI

struct StatisticsDayDetailView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @Environment(\.locale) private var locale
    @State private var editing: RestInterval?
    @State private var workExpanded = false
    let day: StatisticsTimeline.Day
    let calendar: Calendar
    let displayAllDay: Bool
    let showsTimeline: Bool

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    var body: some View {
        StatisticsCard {
            Text(day.date.formatted(dateFormat.weekday(.wide).month(.wide).day()))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            metrics
            if showsTimeline {
                Divider()
                Text("Day timeline")
                    .font(.caption.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                StatisticsDayChart(day: day, displayAllDay: displayAllDay)
            }
            Divider()
            restHistory
            workHistory
            observationGaps
        }
        .sheet(item: $editing) { interval in
            RestIntervalEditor(interval: interval) { correction in
                coordinator.correctRestInterval(id: interval.id, with: correction)
            }
        }
    }

    private var metrics: some View {
        let rest = duration(day.recordedRestDuration)
        let estimate = duration(day.record?.totalBreakDuration ?? 0)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                StatisticsMetric(label: "Recorded rest time", value: rest, color: StatisticsChartColor.rest)
                StatisticsMetric(label: "Historical estimate", value: estimate)
            }
            if let record = day.record {
                HStack(spacing: 6) {
                    Text("Completed: \(record.breaksCompleted)")
                    Text("·").accessibilityHidden(true)
                    Text("Skipped: \(record.breaksSkipped)")
                    if record.breaksEscaped > 0 {
                        Text("·").accessibilityHidden(true)
                        Text("Emergency exits: \(record.breaksEscaped)")
                    }
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }
            Text("Rounds and historical estimates use their saved dates. Intervals use the current time zone.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var restHistory: some View {
        Text("Rest History")
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
        if day.restDetails.isEmpty {
            if (day.record?.totalBreakDuration ?? 0) > 0 {
                Text("Only a historical estimate is available for this day.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No recorded rest intervals.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(day.restDetails) { detail in
                if detail.id != day.restDetails.first?.id { Divider() }
                restRow(detail)
            }
            if day.restDetails.reduce(0, { $0 + $1.creditedDuration }) > day.recordedRestDuration {
                Text("The daily total counts overlapping rest only once.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func restRow(_ detail: StatisticsTimeline.RestDetail) -> some View {
        let interval = detail.interval
        let bounds = interval.displayedBounds
        let showOffset = calendar.timeZone.secondsFromGMT(for: bounds.start)
            != calendar.timeZone.secondsFromGMT(for: bounds.end)
        let start = boundary(bounds.start, includingOffset: showOffset)
        let end = boundary(bounds.end, includingOffset: showOffset)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                restStatus(interval)
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                Button("Edit") { editing = interval }
                    .controlSize(.small)
                    .accessibilityLabel(Text("Edit rest interval starting at \(start)"))
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                GridRow {
                    Text("Start").foregroundStyle(.secondary)
                    Text(start).monospacedDigit()
                }
                GridRow {
                    Text("End").foregroundStyle(.secondary)
                    Text(end).monospacedDigit()
                }
            }
            .font(.caption2)
            .accessibilityElement(children: .combine)

            let length = duration(bounds.end.timeIntervalSince(bounds.start))
            let credit = duration(detail.creditedDuration)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if interval.recordedRange != nil {
                    Text("Full interval: \(length)")
                }
                Text("Counted this day: \(credit)")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)

            ForEach(Array(detail.segments.enumerated()), id: \.offset) { _, segment in
                segmentRow(segment)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func restStatus(_ interval: RestInterval) -> some View {
        switch interval.correction {
        case .excluded:
            Text("Excluded from totals")
        case .bounds:
            Text("Manually corrected")
        case nil:
            if interval.isReminderOnly == true {
                Text("Reminder only")
            } else if interval.startEvidence == interval.endEvidence {
                Text(interval.startEvidence.label)
            } else {
                HStack(spacing: 4) {
                    Text(interval.startEvidence.label)
                    Image(systemName: "arrow.right").accessibilityHidden(true)
                    Text(interval.endEvidence.label)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder
    private var workHistory: some View {
        let work = day.segments.filter { $0.kind == .work }
        if !work.isEmpty {
            Divider()
            if day.clockTransition != nil {
                Text("Work phases")
                    .font(.caption.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                workRows(work)
            } else {
                DisclosureGroup("Work phases", isExpanded: $workExpanded) {
                    workRows(work)
                }
                .font(.caption)
            }
        }
    }

    private func workRows(_ work: [StatisticsTimeline.Segment]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(work.enumerated()), id: \.offset) { _, segment in
                segmentRow(segment)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func segmentRow(_ segment: StatisticsTimeline.Segment) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                StatisticsTimelineSwatch(kind: segment.kind)
                Text(StatisticsChartColor.label(segment.kind))
            }
            Text(StatisticsClockAxis.range(segment.time))
                .monospacedDigit()
            Text(duration(segment.time.interval.duration))
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var observationGaps: some View {
        if !day.inputObservationGaps.isEmpty {
            Divider()
            Text("Input observation gaps")
                .font(.caption.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(day.inputObservationGaps.enumerated()), id: \.offset) { _, gap in
                let showOffset = day.clockTransition != nil
                let start = boundary(gap.start, includingOffset: showOffset)
                let end = boundary(gap.end, includingOffset: showOffset)
                Text("\(start)–\(end)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func boundary(_ date: Date, includingOffset: Bool) -> String {
        let value = date.formatted(dateFormat.month(.abbreviated).day().hour().minute().second())
        guard includingOffset else { return value }
        return "\(value) \(StatisticsClockAxis.utcOffset(calendar.timeZone.secondsFromGMT(for: date)))"
    }

    private func duration(_ seconds: TimeInterval) -> String {
        StatisticsView.restTime(seconds, locale: locale)
    }
}
