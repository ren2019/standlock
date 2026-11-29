import SwiftUI
import StandLockCore

struct StatisticsView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @Environment(\.locale) private var locale
    @State private var period: StatsPeriod = .week
    @State private var anchors: [StatsPeriod: Date] = [:]
    @State private var retainedDay: Date?
    @State private var now = Date()
    @State private var displayAllDay = false
    @State private var yearHeatmap: HeatmapData?

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        calendar.locale = locale
        return calendar
    }

    var body: some View {
        SettingsPageLayout(title: Text("Statistics"), accessory: { periodPicker }) {
            if period == .year {
                yearContent
            } else {
                timelineContent
            }
        }
        .onAppear { refreshClock() }
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { date in
            if period == .year, calendar.isDate(date, inSameDayAs: now) { return }
            refreshClock(to: date)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            refreshClock()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            refreshClock()
        }
        .onChange(of: coordinator.breakHistory.revision) { _ in refreshClock() }
        .onChange(of: locale) { _ in refreshClock() }
    }

    private var periodPicker: some View {
        Picker("Period", selection: Binding(get: { period }, set: { selectPeriod($0) })) {
            ForEach(StatsPeriod.allCases) { item in
                Text(item == .today ? LocalizedStringKey("Day") : LocalizedStringKey(item.rawValue))
                    .tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private var timelineContent: some View {
        let timeline = statistics(for: period, anchor: anchors[period] ?? now)
        let selected = timeline.selection(retaining: retainedDay)
        let selection = Binding(get: { selected }, set: { retainedDay = $0 })

        return VStack(alignment: .leading, spacing: 12) {
            if let day = timeline.days.first(where: { $0.date == selected }) {
                let overview = StatisticsOverviewView(
                    timeline: timeline, period: period, now: now, calendar: calendar, selection: selection,
                    displayAllDay: $displayAllDay, onNavigate: navigate, onCurrent: showCurrent
                )
                let details = StatisticsDayDetailView(
                    day: day, calendar: calendar, displayAllDay: displayAllDay, showsTimeline: period != .today
                )
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        overview.frame(minWidth: 455, maxWidth: .infinity)
                        details.frame(width: 285)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        overview
                        details
                    }
                }
            }
            if !timeline.aggregate.pomodoro.isEmpty || timeline.aggregate.pomodoroEstimatedBreakTime > 0 {
                PomodoroStatsCard(tallies: timeline.aggregate.pomodoro, formattedTime: formattedTime)
                if timeline.aggregate.pomodoroEstimatedBreakTime > 0 {
                    estimateRow("Pomodoro break estimate", seconds: timeline.aggregate.pomodoroEstimatedBreakTime)
                }
            }
        }
        .frame(maxWidth: 1_128, alignment: .leading)
    }

    @ViewBuilder
    private var yearContent: some View {
        let stats = coordinator.breakHistory.aggregateStats(for: .year, referenceDate: now)
        yearMetrics(stats)
        if !stats.pomodoro.isEmpty {
            PomodoroStatsCard(tallies: stats.pomodoro, formattedTime: formattedTime)
        }
        if let yearHeatmap {
            YearHeatmapView(data: yearHeatmap, activeDays: stats.activeDays)
        }
        RestHistoryView(intervals: coordinator.breakHistory.restIntervals(for: .year, referenceDate: now))
    }

    private func statistics(for period: StatsPeriod, anchor: Date) -> StatisticsTimeline {
        StatisticsTimeline(
            history: coordinator.statisticsHistory(at: now), period: period, anchor: anchor, now: now, calendar: calendar
        )
    }

    private func selectPeriod(_ next: StatsPeriod) {
        guard next != period else { return }
        let previous = period == .year ? retainedDay : statistics(for: period, anchor: anchors[period] ?? now)
            .selection(retaining: retainedDay)
        period = next
        guard next != .year else {
            retainedDay = previous
            refreshClock()
            return
        }

        if next == .today {
            anchors[next] = previous
            retainedDay = previous
        } else {
            let destination = statistics(for: next, anchor: anchors[next] ?? now)
            retainedDay = destination.calendarRange.end <= now ? destination.selection(retaining: previous) : nil
        }
    }

    private func navigate(to anchor: Date) {
        let destination = statistics(for: period, anchor: anchor)
        if period != .today, destination.calendarRange.end > now {
            showCurrent()
        } else {
            let previous = statistics(for: period, anchor: anchors[period] ?? now).selection(retaining: retainedDay)
            anchors[period] = anchor
            retainedDay = destination.selection(retaining: previous)
        }
    }

    private func showCurrent() {
        anchors[period] = nil
        retainedDay = nil
    }

    private func refreshClock(to date: Date = Date()) {
        now = date
        if period == .year {
            yearHeatmap = HeatmapData(history: coordinator.breakHistory, referenceDate: date, locale: locale)
        }
    }

    private func yearMetrics(_ s: AggregateStats) -> some View {
        return VStack(spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
                StatCard(icon: "checkmark.circle", label: "Completed", value: "\(s.totalCompleted)", color: .green)
                StatCard(icon: "forward.end", label: "Skipped", value: "\(s.totalSkipped)", color: .orange)
                StatCard(icon: "chart.bar", label: "Completion", value: "\(Int(s.completionRate * 100))%", color: .blue)
                StatCard(icon: "flame", label: "Streak", value: "\(s.currentStreak)d", color: .red)
                StatCard(icon: "trophy", label: "Best Streak", value: "\(s.bestStreak)d", color: .purple)
                StatCard(icon: "clock", label: "Recorded rest time", value: Self.restTime(s.recordedBreakTime, locale: locale), color: .cyan)
            }
            if s.legacyEstimatedBreakTime > 0 || s.pomodoroEstimatedBreakTime > 0 {
                VStack(spacing: 6) {
                    if s.legacyEstimatedBreakTime > 0 {
                        estimateRow("Historical estimate", seconds: s.legacyEstimatedBreakTime)
                    }
                    if s.pomodoroEstimatedBreakTime > 0 {
                        estimateRow("Pomodoro break estimate", seconds: s.pomodoroEstimatedBreakTime)
                    }
                }
                .padding(12)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func estimateRow(_ label: LocalizedStringKey, seconds: TimeInterval) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(Self.restTime(seconds, locale: locale)).monospacedDigit()
        }
        .font(.caption)
    }

    static func restTime(_ seconds: TimeInterval, locale: Locale) -> String {
        var calendar = Calendar.current
        calendar.locale = locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: seconds.rounded(.down)) ?? "0"
    }

    private func formattedTime(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }
}

// MARK: - Pomodoro Card

/// The period's Pomodoro numbers, shown only when a session ran in it.
private struct PomodoroStatsCard: View {
    let tallies: PomodoroTallies
    let formattedTime: (TimeInterval) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pomodoro").font(.subheadline).fontWeight(.semibold)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                StatCard(icon: "timer", label: "Focus time", value: formattedTime(tallies.focusSeconds), color: .orange)
                StatCard(icon: "repeat", label: "Rounds", value: "\(tallies.rounds)", color: .blue)
                StatCard(icon: "flag.checkered", label: "Finished", value: "\(tallies.sessionsFinished)", color: .green)
                StatCard(icon: "stop.circle", label: "Unfinished", value: "\(tallies.sessionsAbandoned)", color: .secondary)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Heatmap Color

private func heatmapColor(count: Int, maxCount: Int) -> Color {
    guard maxCount > 0, count > 0 else {
        return Color(.systemGray).opacity(0.15)
    }
    let ratio = Double(count) / Double(maxCount)
    switch ratio {
    case ..<0.25: return .green.opacity(0.3)
    case ..<0.50: return .green.opacity(0.5)
    case ..<0.75: return .green.opacity(0.7)
    default:      return .green.opacity(1.0)
    }
}

// MARK: - Year Heatmap View

private struct YearHeatmapView: View {
    let data: HeatmapData
    @Environment(\.locale) private var locale
    let activeDays: Int

    private let cellSize: CGFloat = 11
    private let cellSpacing: CGFloat = 3
    private let labelWidth: CGFloat = 28

    private var gridWidth: CGFloat {
        CGFloat(data.weeks.count) * (cellSize + cellSpacing) - cellSpacing
    }

    private var gridHeight: CGFloat {
        7 * (cellSize + cellSpacing) - cellSpacing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Break Activity").font(.subheadline).fontWeight(.semibold)
                Spacer()
                Text("\(activeDays) days with breaks")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        monthLabelsRow
                        HStack(alignment: .top, spacing: 0) {
                            dayLabelsColumn
                            canvas
                            Color.clear.frame(width: 1, height: 1).id("heatmap-end")
                        }
                    }
                }
                .onAppear {
                    proxy.scrollTo("heatmap-end", anchor: .trailing)
                }
            }

            legendRow
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
        .transition(.opacity.combined(with: .scale(scale: 0.98)))
    }

    private var canvas: some View {
        Canvas { context, _ in
            for col in 0..<data.weeks.count {
                for row in 0..<7 {
                    let x = CGFloat(col) * (cellSize + cellSpacing)
                    let y = CGFloat(row) * (cellSize + cellSpacing)
                    let rect = CGRect(x: x, y: y, width: cellSize, height: cellSize)
                    let path = Path(roundedRect: rect, cornerRadius: 2)

                    if let day = data.weeks[col][row] {
                        let color = heatmapColor(count: day.breakCount, maxCount: data.maxCount)
                        context.fill(path, with: .color(color))
                        if day.dateKey == data.todayKey {
                            context.stroke(path, with: .color(.accentColor), lineWidth: 1.5)
                        }
                    }
                }
            }
        }
        .frame(width: gridWidth, height: gridHeight)
    }

    private var monthLabelsRow: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: labelWidth, height: 12)
            ForEach(0..<data.weeks.count, id: \.self) { col in
                if let label = data.monthLabels[col] {
                    Text(label)
                        .font(.caption2)
                        .fixedSize()
                        .foregroundStyle(.secondary)
                        .frame(width: cellSize + cellSpacing, alignment: .leading)
                } else {
                    Color.clear.frame(width: cellSize + cellSpacing, height: 12)
                }
            }
        }
    }

    private var dayLabelsColumn: some View {
        VStack(spacing: cellSpacing) {
            ForEach(0..<7, id: \.self) { row in
                if row == 0 || row == 2 || row == 4 {
                    Text(WeekdaySymbols(locale: locale).mondayFirst[row])
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                        .frame(width: labelWidth, height: cellSize, alignment: .trailing)
                } else {
                    Color.clear.frame(width: labelWidth, height: cellSize)
                }
            }
        }
    }

    private var legendRow: some View {
        HStack(spacing: 3) {
            Spacer()
            Text("Less").font(.system(size: 10)).foregroundStyle(.secondary)
            ForEach([0.15, 0.3, 0.5, 0.7, 1.0], id: \.self) { opacity in
                RoundedRectangle(cornerRadius: 2)
                    .fill(opacity == 0.15 ? Color(.systemGray).opacity(0.15) : .green.opacity(opacity))
                    .frame(width: cellSize, height: cellSize)
            }
            Text("More").font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Stat Card

private struct StatCard: View {
    let icon: String
    let label: LocalizedStringKey
    let value: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption2).accessibilityHidden(true)
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            Text(value)
                .font(.title2).fontWeight(.bold)
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Heatmap Data

private struct HeatmapData {
    struct HeatmapDay {
        let dateKey: String
        let breakCount: Int
    }

    let weeks: [[HeatmapDay?]]
    let monthLabels: [Int: String]
    let maxCount: Int
    let todayKey: String

    init(history: BreakHistory, referenceDate: Date, locale: Locale) {
        let calendar = Calendar.current
        let monthNames = shortMonthSymbols(for: calendar, locale: locale)
        todayKey = DailyBreakRecord.dateKey(from: referenceDate)

        var weeksArray: [[HeatmapDay?]] = Array(repeating: Array(repeating: nil, count: 7), count: 53)
        var labels: [Int: String] = [:]
        var maxBreaks = 0
        var lastMonth = -1
        var lastLabelCol = -10

        let startDate = calendar.date(byAdding: .day, value: -364, to: referenceDate) ?? referenceDate
        // Column 0 begins on the Monday of the earliest week so every column is one real
        // Mon-Sun week. Slicing the window into raw 7-day blocks would put two different
        // calendar weeks in the same column whenever the window does not start on a Monday.
        let startColumnOffset = (calendar.component(.weekday, from: startDate) + 5) % 7

        for dayOffset in 0..<365 {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: startDate) else { continue }
            let key = DailyBreakRecord.dateKey(from: day)
            let weekday = calendar.component(.weekday, from: day)
            let row = (weekday + 5) % 7
            let col = (startColumnOffset + dayOffset) / 7

            let breakCount = history.record(for: key)?.breaksCompleted ?? 0
            if breakCount > maxBreaks { maxBreaks = breakCount }

            weeksArray[col][row] = HeatmapDay(dateKey: key, breakCount: breakCount)

            let month = calendar.component(.month, from: day)
            if month != lastMonth {
                lastMonth = month
                if col - lastLabelCol >= 3 {
                    labels[col] = monthNames[month - 1]
                    lastLabelCol = col
                }
            }
        }

        weeks = weeksArray
        monthLabels = labels
        self.maxCount = maxBreaks
    }
}
