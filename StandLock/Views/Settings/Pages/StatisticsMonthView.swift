import StandLockCore
import SwiftUI

struct StatisticsMonthView: View {
    @Environment(\.locale) private var locale
    let days: [StatisticsTimeline.Day]
    let today: Date
    let calendar: Calendar
    @Binding var selection: Date

    private let columns = Array(repeating: GridItem(.flexible(minimum: 24), spacing: 4), count: 7)
    private let heatColors = [
        Color(red: 0.88, green: 0.95, blue: 0.90),
        Color(red: 0.71, green: 0.87, blue: 0.79),
        Color(red: 0.48, green: 0.75, blue: 0.64),
        Color(red: 0.20, green: 0.51, blue: 0.40),
        Color(red: 0.09, green: 0.38, blue: 0.30),
    ]
    private let heatLabels: [LocalizedStringKey] = [
        "Under 15 min", "15 to under 30 min", "30 to under 60 min", "60 to under 120 min", "120 min or more",
    ]

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 4) {
            let symbols = calendar.shortStandaloneWeekdaySymbols
            ForEach(0..<7) { index in
                Text(symbols[(index + 1) % 7])
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            if let first = days.first {
                let leading = (calendar.component(.weekday, from: first.date) + 5) % 7
                ForEach(0..<leading, id: \.self) { _ in
                    Color.clear.frame(height: 36).accessibilityHidden(true)
                }
            }
            ForEach(days, content: cell)
        }
        Divider()
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(heatColors.indices, id: \.self) { index in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(heatColors[index])
                        .frame(width: 14, height: 10)
                        .accessibilityHidden(true)
                    Text(heatLabels[index]).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func cell(_ day: StatisticsTimeline.Day) -> some View {
        let selected = selection == day.date
        let shape = RoundedRectangle(cornerRadius: 5)
        let date = day.date.formatted(
            dateFormat.weekday(.wide).year().month().day()
        )
        let status = statusText(day)
        return StatisticsDateButton(isEnabled: day.date <= today, action: { selection = day.date }) {
            VStack(spacing: 2) {
                Text(calendar.component(.day, from: day.date), format: .number)
                    .font(.caption.weight(selected ? .semibold : .regular))
                status
                    .font(.caption2)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(cellForeground(day.monthStatus))
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(cellBackground(day.monthStatus), in: shape)
            .overlay(shape.strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .opacity(day.date > today ? 0.56 : 1)
        .accessibilityLabel(Text(date))
        .accessibilityValue(status)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("statistics.monthDay")
    }

    private func statusText(_ day: StatisticsTimeline.Day) -> Text {
        switch day.monthStatus {
        case .recorded:
            Text(StatisticsView.restTime(day.recordedRestDuration, locale: locale))
        case .zero:
            Text("0 min recorded")
        case .estimated:
            Text("Estimate")
        case .noData:
            Text("No records")
        }
    }

    private func cellBackground(_ status: StatisticsTimeline.MonthStatus) -> Color {
        if case .recorded(let band) = status {
            return heatColors[band.rawValue - 1]
        }
        return .secondary.opacity(0.12)
    }

    private func cellForeground(_ status: StatisticsTimeline.MonthStatus) -> Color {
        if case .recorded(let band) = status {
            return band.rawValue >= 4 ? .white : .black.opacity(0.87)
        }
        return .primary
    }
}
