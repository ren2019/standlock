import StandLockCore
import SwiftUI

struct StatisticsWeekChart: View {
    @Environment(\.locale) private var locale
    let days: [StatisticsTimeline.Day]
    let today: Date
    let calendar: Calendar
    let displayAllDay: Bool
    @Binding var selection: Date

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    var body: some View {
        let segments = days.flatMap(\.segments)
        let axis = StatisticsClockAxis(segments: segments, displayAllDay: displayAllDay)
        let height: CGFloat = segments.isEmpty ? 122 : 204

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                ZStack(alignment: .top) {
                    Canvas { context, size in
                        drawWeek(in: context, size: size, axis: axis)
                    }
                    .frame(height: height)
                    .accessibilityHidden(true)
                    HStack(spacing: 0) {
                        ForEach(days) { day in
                            dateButton(day, height: height)
                        }
                    }
                    if segments.isEmpty {
                        Text("No intervals to plot this week")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .frame(height: height)
                            .allowsHitTesting(false)
                    }
                }
                GeometryReader { proxy in
                    ForEach(axis.ticks, id: \.self) { tick in
                        Text(StatisticsClockAxis.clock(tick))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .position(x: proxy.size.width / 2, y: height * axis.position(tick))
                    }
                }
                .frame(width: 35, height: height)
                .accessibilityHidden(true)
            }
            StatisticsClockTransitionNote(days: days)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Shared local time axis"))
    }

    private func dateButton(_ day: StatisticsTimeline.Day, height: CGFloat) -> some View {
        let isSelected = selection == day.date
        let localDate = day.date.formatted(
            dateFormat.weekday(.wide).year().month().day()
        )
        let weekday = day.date.formatted(dateFormat.weekday(.abbreviated))
        return StatisticsDateButton(isEnabled: day.date <= today, action: { selection = day.date }) {
            VStack(spacing: 4) {
                Color.clear.frame(height: height)
                VStack(spacing: 1) {
                    Text(weekday)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(calendar.component(.day, from: day.date), format: .number)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .opacity(day.date > today ? 0.5 : 1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(localDate))
        .accessibilityValue(dayAccessibilityValue(day))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("statistics.weekDay")
    }

    private func dayAccessibilityValue(_ day: StatisticsTimeline.Day) -> Text {
        if !day.hasSelectableData { return Text("No records") }
        let work = StatisticsView.restTime(day.workDuration, locale: locale)
        let rest = StatisticsView.restTime(day.recordedRestDuration, locale: locale)
        return Text("Work: \(work), recorded rest: \(rest)")
    }

    private func drawWeek(in context: GraphicsContext, size: CGSize, axis: StatisticsClockAxis) {
        guard !days.isEmpty else { return }
        let width = size.width / CGFloat(days.count)
        let guide = Color.secondary.opacity(0.22)
        for (index, day) in days.enumerated() {
            let column = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: size.height)
            if selection == day.date {
                context.fill(Path(roundedRect: column.insetBy(dx: 1, dy: 0), cornerRadius: 5),
                             with: .color(.accentColor.opacity(0.12)))
            }
            if let transition = day.clockTransition {
                StatisticsChartMark.drawClockChange(transition, in: context, track: column, axis: axis, vertical: true)
            }
        }

        let rules = Path { path in
            for tick in axis.ticks {
                let y = min(size.height - 0.5, max(0.5, size.height * axis.position(tick)))
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            for index in 1..<days.count {
                let x = CGFloat(index) * width
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
        }
        context.stroke(rules, with: .color(guide), lineWidth: 1)

        for (index, day) in days.enumerated() {
            let column = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: size.height)
            for segment in day.segments {
                StatisticsChartMark.draw(segment, in: context, track: column, axis: axis,
                                         transition: day.clockTransition, vertical: true)
            }
        }
    }
}
