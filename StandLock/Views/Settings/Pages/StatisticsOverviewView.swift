import StandLockCore
import SwiftUI

struct StatisticsOverviewView: View {
    @Environment(\.locale) private var locale
    let timeline: StatisticsTimeline
    let period: StatsPeriod
    let now: Date
    let calendar: Calendar
    @Binding var selection: Date
    @Binding var displayAllDay: Bool
    let onNavigate: (Date) -> Void
    let onCurrent: () -> Void

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    var body: some View {
        StatisticsCard {
            header
            Divider()
            metrics
            Divider()
            if period == .month {
                StatisticsMonthView(days: timeline.days, today: calendar.startOfDay(for: now),
                                    calendar: calendar, selection: $selection)
            } else {
                timelineControls
                if period == .week {
                    StatisticsWeekChart(days: timeline.days, today: calendar.startOfDay(for: now),
                                        calendar: calendar, displayAllDay: displayAllDay, selection: $selection)
                    legacySummary
                } else if let day = timeline.days.first {
                    StatisticsDayChart(day: day, displayAllDay: displayAllDay)
                }
                Divider()
                StatisticsTimelineLegend()
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(rangeLabel).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                stepButton(-1, icon: "chevron.left", label: "Previous period")
                Button(currentLabel, action: onCurrent)
                    .disabled(timeline.calendarRange.end > now)
                stepButton(1, icon: "chevron.right", label: "Next period")
            }
            .controlSize(.small)
        }
    }

    private var title: LocalizedStringKey {
        switch period {
        case .today: "Day timeline"
        case .week: "Week timeline"
        case .month: "Monthly rest heatmap"
        case .year: "Year"
        }
    }

    private var currentLabel: LocalizedStringKey {
        switch period {
        case .today: "Today"
        case .week: "This week"
        case .month: "This month"
        case .year: "Year"
        }
    }

    private var rangeLabel: String {
        let start = timeline.calendarRange.start
        switch period {
        case .month:
            return start.formatted(dateFormat.year().month(.wide))
        case .week:
            let end = timeline.days.last?.date ?? start
            let style = Date.IntervalFormatStyle(locale: locale, timeZone: calendar.timeZone)
                .year().month(.abbreviated).day()
            return style.format(start..<end)
        default:
            return start.formatted(dateFormat.year().month(.abbreviated).day())
        }
    }

    private func stepButton(_ offset: Int, icon: String, label: LocalizedStringKey) -> some View {
        let anchor = timeline.adjacentAnchor(by: offset)
        return Button {
            if let anchor { onNavigate(anchor) }
        } label: {
            Image(systemName: icon)
        }
        .accessibilityLabel(Text(label))
        .disabled(anchor == nil)
    }

    private var metrics: some View {
        let aggregate = timeline.aggregate
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                StatisticsMetric(label: "Recorded rest time", value: duration(aggregate.recordedBreakTime),
                                 color: StatisticsChartColor.rest)
                StatisticsMetric(label: "Work phases", value: duration(timeline.workDuration))
                StatisticsMetric(label: "Historical estimate", value: duration(aggregate.legacyEstimatedBreakTime))
            }
            HStack(spacing: 8) {
                Text("Rest intervals: \(timeline.restCount)")
                Text("·").accessibilityHidden(true)
                Text("Completed: \(aggregate.totalCompleted)")
                Text("·").accessibilityHidden(true)
                Text("Skipped: \(aggregate.totalSkipped)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }

    private var timelineControls: some View {
        HStack {
            Text("Local time").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if timeline.days.contains(where: { !$0.segments.isEmpty }) {
                let label: LocalizedStringKey = displayAllDay ? "Focus on recorded hours" : "Show full day"
                Button(label) { displayAllDay.toggle() }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var legacySummary: some View {
        let days = timeline.days.filter { $0.record != nil && $0.date <= calendar.startOfDay(for: now) }
        if days.contains(where: { ($0.record?.totalBreakDuration ?? 0) > 0 })
            || (!days.isEmpty && timeline.days.allSatisfy { $0.segments.isEmpty }) {
            let maximum = max(1, days.compactMap { $0.record?.totalBreakDuration }.max() ?? 0)
            Divider()
            Text("Daily historical estimates").font(.caption.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(days) { day in
                if let record = day.record {
                    HStack(spacing: 8) {
                        Text(day.date.formatted(dateFormat.month(.abbreviated).day()))
                            .frame(minWidth: 52, alignment: .leading)
                        GeometryReader { proxy in
                            Capsule()
                                .fill(.secondary.opacity(0.15))
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(.secondary.opacity(0.65))
                                        .frame(width: proxy.size.width * record.totalBreakDuration / maximum)
                                }
                        }
                        .frame(height: 5)
                        .accessibilityHidden(true)
                        Text(duration(record.totalBreakDuration))
                            .monospacedDigit()
                        Text("Completed: \(record.breaksCompleted)")
                        Text("Skipped: \(record.breaksSkipped)")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func duration(_ seconds: TimeInterval) -> String {
        StatisticsView.restTime(seconds, locale: locale)
    }
}

struct StatisticsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SettingsTokens.cardRadius)
        VStack(alignment: .leading, spacing: 10) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.28), in: shape)
        .overlay(shape.strokeBorder(.secondary.opacity(0.14)).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
    }
}

struct StatisticsMetric: View {
    let label: LocalizedStringKey
    let value: String
    var color: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
