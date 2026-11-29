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

struct StatisticsTimelineSwatch: View {
    let kind: StatisticsTimeline.Kind

    var body: some View {
        Canvas { context, size in
            StatisticsChartMark.draw(kind, in: context, rect: CGRect(origin: .zero, size: size))
        }
        .frame(width: 15, height: 10)
        .accessibilityHidden(true)
    }
}

enum StatisticsChartColor {
    static let work = Color(red: 0.21, green: 0.47, blue: 0.73)
    static let rest = Color(red: 0.08, green: 0.52, blue: 0.41)

    static func label(_ kind: StatisticsTimeline.Kind) -> LocalizedStringKey {
        switch kind {
        case .work: "Work phases"
        case .observedRest: "Observed or confirmed rest"
        case .inferredRest: "Inferred rest"
        case .pending: "Pending confirmation"
        }
    }
}

struct StatisticsClockAxis {
    let start: TimeInterval
    let end: TimeInterval

    init(segments: [StatisticsTimeline.Segment], displayAllDay: Bool) {
        if !displayAllDay, let first = segments.map(\.time.startSecond).min(),
           let last = segments.map(\.time.endSecond).max() {
            start = max(0, floor((first - 600) / 7_200) * 7_200)
            end = min(86_400, ceil((last + 600) / 7_200) * 7_200)
        } else {
            start = 0
            end = 86_400
        }
    }

    var ticks: [TimeInterval] {
        let span = end - start
        let step = span <= 14_400 ? 3_600.0 : span <= 36_000 ? 7_200.0 : 10_800.0
        return Array(stride(from: start, to: end - step * 0.5, by: step)) + [end]
    }

    func position(_ seconds: TimeInterval) -> CGFloat {
        CGFloat(min(1, max(0, (seconds - start) / (end - start))))
    }

    static func clock(_ seconds: TimeInterval, includeSeconds: Bool = false) -> String {
        let time = Int(seconds.rounded(.down))
        if includeSeconds {
            return String(format: "%02d:%02d:%02d", time / 3_600, time / 60 % 60, time % 60)
        }
        return String(format: "%02d:%02d", time / 3_600, time / 60 % 60)
    }

    static func range(_ span: StatisticsTimeline.ClockSpan) -> String {
        "\(clock(span.startSecond, includeSeconds: true))–\(clock(span.endSecond, includeSeconds: true)) \(utcOffset(span.utcOffset))"
    }

    static func utcOffset(_ offset: Int) -> String {
        let minutes = abs(offset) / 60
        let sign = offset < 0 ? "−" : "+"
        return "UTC" + sign + String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}

private struct StatisticsClockTransitionNote: View {
    let days: [StatisticsTimeline.Day]

    var body: some View {
        if days.contains(where: { $0.clockTransition?.kind == .repeated }) {
            Text("Repeated clock times use two lanes.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        if days.contains(where: { $0.clockTransition?.kind == .skipped }) {
            Text("The shaded clock gap marks a change to daylight saving time.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

private enum StatisticsChartMark {
    static func draw(
        _ segment: StatisticsTimeline.Segment, in context: GraphicsContext, track: CGRect,
        axis: StatisticsClockAxis, transition: StatisticsTimeline.ClockTransition?, vertical: Bool
    ) {
        let start = axis.position(segment.time.startSecond)
        let end = axis.position(segment.time.endSecond)
        guard end > start else { return }
        let repeated = transition.map {
            $0.kind == .repeated && segment.time.startSecond >= $0.startSecond && segment.time.endSecond <= $0.endSecond
        } ?? false
        let breadth: CGFloat = repeated ? 0.30 : 0.52
        let inset: CGFloat = repeated ? (segment.time.isRepeated ? 0.54 : 0.16) : 0.24
        let rect: CGRect
        if vertical {
            rect = CGRect(x: track.minX + track.width * inset, y: track.minY + track.height * start,
                          width: track.width * breadth, height: track.height * (end - start))
        } else {
            let height = repeated ? track.height * 0.43 : track.height
            let y = repeated && segment.time.isRepeated ? track.maxY - height : track.minY
            rect = CGRect(x: track.minX + track.width * start, y: y,
                          width: track.width * (end - start), height: height)
        }
        draw(segment.kind, in: context, rect: rect)
    }

    static func drawClockChange(
        _ transition: StatisticsTimeline.ClockTransition, in context: GraphicsContext,
        track: CGRect, axis: StatisticsClockAxis, vertical: Bool
    ) {
        let start = axis.position(transition.startSecond)
        let end = axis.position(transition.endSecond)
        guard end > start else { return }
        let rect = vertical
            ? CGRect(x: track.minX, y: track.height * start, width: track.width, height: track.height * (end - start))
            : CGRect(x: track.width * start, y: track.minY, width: track.width * (end - start), height: track.height)
        let shape = Path(rect)
        if transition.kind == .skipped {
            context.fill(shape, with: .color(.secondary.opacity(0.12)))
            hatch(in: context, rect: rect, shape: shape, color: .secondary.opacity(0.25), spacing: 6)
        } else {
            context.stroke(shape, with: .color(.secondary.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        }
    }

    static func draw(_ kind: StatisticsTimeline.Kind, in context: GraphicsContext, rect: CGRect) {
        let shape = Path(roundedRect: rect, cornerRadius: min(2, min(rect.width, rect.height) / 3))
        switch kind {
        case .work:
            context.fill(shape, with: .color(StatisticsChartColor.work))
        case .observedRest:
            context.fill(shape, with: .color(StatisticsChartColor.rest))
        case .inferredRest:
            context.fill(shape, with: .color(StatisticsChartColor.rest.opacity(0.28)))
            hatch(in: context, rect: rect, shape: shape, color: StatisticsChartColor.rest, spacing: 4)
            context.stroke(shape, with: .color(StatisticsChartColor.rest), lineWidth: 0.65)
        case .pending:
            context.fill(shape, with: .color(.secondary.opacity(0.16)))
            context.stroke(shape, with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
        }
    }

    private static func hatch(in context: GraphicsContext, rect: CGRect, shape: Path, color: Color, spacing: CGFloat) {
        var clipped = context
        clipped.clip(to: shape)
        let lines = Path { path in
            for x in stride(from: rect.minX - rect.height, to: rect.maxX, by: spacing) {
                path.move(to: CGPoint(x: x, y: rect.maxY))
                path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            }
        }
        clipped.stroke(lines, with: .color(color), lineWidth: 1)
    }
}
