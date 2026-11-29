import Foundation

/// A single view of the evidence, used for both the clock axis and its totals.
public struct StatisticsTimeline: Sendable {
    public enum Kind: Sendable {
        case observedRest, inferredRest, pending, work

        var isRecordedRest: Bool { self == .inferredRest || self == .observedRest }
    }

    public enum RestBand: Int, Sendable {
        case under15 = 1, under30, under60, under120, atLeast120

        fileprivate init(duration: TimeInterval) {
            switch duration {
            case ..<(15 * 60): self = .under15
            case ..<(30 * 60): self = .under30
            case ..<(60 * 60): self = .under60
            case ..<(120 * 60): self = .under120
            default: self = .atLeast120
            }
        }
    }

    public enum MonthStatus: Equatable, Sendable {
        case recorded(RestBand), zero, estimated, noData
    }

    public struct ClockSpan: Hashable, Sendable {
        public let interval: DateInterval
        public let startSecond: TimeInterval
        public let endSecond: TimeInterval
        public let utcOffset: Int
        public let isRepeated: Bool
    }

    public struct ClockTransition: Equatable, Sendable {
        public enum Kind: Sendable {
            case skipped, repeated
        }

        public let kind: Kind
        public let startSecond: TimeInterval
        public let endSecond: TimeInterval
    }

    public struct Segment: Hashable, Sendable {
        public let kind: Kind
        public let time: ClockSpan
    }

    public struct RestDetail: Identifiable, Sendable {
        public var id: UUID { interval.id }
        public let interval: RestInterval
        public let segments: [Segment]

        public var creditedDuration: TimeInterval {
            segments.filter { $0.kind.isRecordedRest }.reduce(0) { $0 + $1.time.interval.duration }
        }
    }

    public struct Day: Identifiable, Sendable {
        public var id: Date { date }
        public let date: Date
        public let record: DailyBreakRecord?
        public let segments: [Segment]
        public let restDetails: [RestDetail]
        public let inputObservationGaps: [DateInterval]
        public let clockTransition: ClockTransition?
        let hasWorkEvidence: Bool

        public var recordedRestDuration: TimeInterval {
            segments.filter { $0.kind.isRecordedRest }.reduce(0) { $0 + $1.time.interval.duration }
        }

        public var workDuration: TimeInterval {
            segments.filter { $0.kind == .work }.reduce(0) { $0 + $1.time.interval.duration }
        }

        public var monthStatus: MonthStatus {
            let duration = recordedRestDuration
            if duration > 0 { return .recorded(RestBand(duration: duration)) }
            if hasIntervalEvidence { return .zero }
            if (record?.totalBreakDuration ?? 0) > 0 { return .estimated }
            return .noData
        }

        public var hasSelectableData: Bool { hasIntervalEvidence || hasOrdinarySummary }

        public var hasOrdinarySummary: Bool {
            guard let record else { return false }
            if record.totalBreakDuration > 0 { return true }
            // Pomodoro outcomes share the daily break counters.
            let hasPomodoro = record.pomodoroTallies?.isEmpty == false || (record.pomodoroBreakSeconds ?? 0) > 0
            return !hasPomodoro && (record.totalBreaks > 0 || (record.breaksDeferred ?? 0) > 0)
        }

        private var hasIntervalEvidence: Bool {
            hasWorkEvidence || !restDetails.isEmpty || !inputObservationGaps.isEmpty
        }
    }

    public let days: [Day]
    public let aggregate: AggregateStats
    public let calendarRange: DateInterval
    public let range: DateInterval
    public let workDuration: TimeInterval
    public let restCount: Int

    private let period: StatsPeriod
    private let calendar: Calendar
    private let today: Date
    private let oldestDay: Date

    public init(history: BreakHistory, period: StatsPeriod, anchor: Date, now: Date, calendar: Calendar) {
        let anchor = min(anchor, now)
        let today = calendar.startOfDay(for: now)
        let bounds = Self.periodBounds(for: period, anchor: anchor, calendar: calendar)
        let range = DateInterval(start: bounds.start, end: min(bounds.end, now))
        let restStart = max(range.start, history.intervalTimingBeganAt ?? range.start)
        let restIntervals = history.timelineRestIntervals
        let workIntervals = history.timelineWorkIntervals
        let gaps = history.timelineInputObservationGaps

        let restRows = restIntervals.compactMap { interval -> (RestInterval, [StatisticsTimelineEvidence])? in
            let bounds = interval.displayedBounds
            guard Self.isVisible(start: bounds.start, end: bounds.end, from: range.start, through: range.end) else {
                return nil
            }
            let evidence = StatisticsTimelineEvidence.rest(interval, from: restStart, through: range.end)
            return (interval, evidence)
        }.sorted { lhs, rhs in
            let left = lhs.0.displayedBounds.start
            let right = rhs.0.displayedBounds.start
            return left == right ? lhs.0.id.uuidString < rhs.0.id.uuidString : left > right
        }

        let visibleWork = workIntervals.filter { interval in
            guard interval.start < interval.knownThrough || interval.isOpen else { return false }
            return Self.isVisible(start: interval.start, end: interval.knownThrough, from: range.start, through: range.end)
                || (interval.isOpen && interval.start == now && range.end == now)
        }
        let workEvidence = visibleWork.compactMap { interval -> StatisticsTimelineEvidence? in
            let start = max(interval.start, range.start)
            let end = min(interval.knownThrough, range.end)
            guard start < end else { return nil }
            return StatisticsTimelineEvidence(kind: .work, start: start, end: end)
        }
        let visibleGaps = gaps.compactMap {
            Self.clipped(start: $0.start, end: $0.end ?? now, from: range.start, through: range.end)
        }
        let normalized = StatisticsTimelineEvidence.normalized(workEvidence + restRows.flatMap { $0.1 })

        var dayStart = bounds.start
        var days: [Day] = []
        while dayStart < bounds.end, let day = calendar.dateInterval(of: .day, for: dayStart) {
            let clock = StatisticsClock(day: day, calendar: calendar)
            let dayEnd = min(day.end, now)
            let restDetails = restRows.compactMap { interval, evidence -> RestDetail? in
                let bounds = interval.displayedBounds
                guard dayStart <= today, Self.isVisible(start: bounds.start, end: bounds.end,
                                                        from: day.start, through: dayEnd) else {
                    return nil
                }
                return RestDetail(interval: interval, segments: evidence.flatMap(clock.segments))
            }
            let key = DailyBreakRecord.dateKey(from: dayStart, timeZone: calendar.timeZone)
            days.append(Day(
                date: dayStart,
                record: dayStart <= today ? history.record(for: key) : nil,
                segments: normalized.flatMap(clock.segments),
                restDetails: restDetails,
                inputObservationGaps: visibleGaps.compactMap {
                    Self.clipped(start: $0.start, end: $0.end, from: day.start, through: day.end)
                }.sorted { $0.start < $1.start },
                clockTransition: clock.transition,
                hasWorkEvidence: dayStart <= today && visibleWork.contains {
                    Self.isVisible(start: $0.start, end: $0.knownThrough, from: day.start, through: dayEnd)
                        || ($0.isOpen && $0.start == now && dayStart == today)
                }
            ))
            dayStart = day.end
        }

        self.period = period
        self.calendar = calendar
        self.today = today
        self.oldestDay = calendar.startOfDay(for: [
            history.records.keys.min().flatMap { DailyBreakRecord.date(from: $0, timeZone: calendar.timeZone) },
            restIntervals.map { $0.displayedBounds.start }.min(),
            workIntervals.map(\.start).min(),
            gaps.map(\.start).min(),
            today,
        ].compactMap { $0 }.min() ?? today)
        self.days = days
        self.calendarRange = bounds
        self.range = range
        self.workDuration = days.reduce(0) { $0 + $1.workDuration }
        self.restCount = restRows.count { _, evidence in evidence.contains { $0.kind.isRecordedRest } }
        self.aggregate = history.aggregateStats(
            records: days.compactMap(\.record),
            recordedBreakTime: days.reduce(0) { $0 + $1.recordedRestDuration },
            referenceDate: min(days.last?.date ?? anchor, now),
            calendar: calendar
        )
    }

    /// Callers pass a selected date to preserve an explicit selection during refresh or navigation.
    public func selection(retaining date: Date? = nil) -> Date {
        if let date {
            let day = calendar.startOfDay(for: date)
            if day >= calendarRange.start && day < calendarRange.end && day <= today { return day }
        }
        return days.last(where: \.hasSelectableData)?.date
            ?? (today < calendarRange.end ? today : calendarRange.start)
    }

    /// Adjacent days and periods may be empty. The archive bounds depend on the oldest saved evidence.
    public func adjacentAnchor(by offset: Int) -> Date? {
        let component: Calendar.Component
        switch period {
        case .today: component = .day
        case .week: component = .weekOfYear
        case .month: component = .month
        case .year: return nil
        }
        guard let candidate = calendar.date(byAdding: component, value: offset, to: calendarRange.start),
              candidate <= today,
              offset >= 0 || Self.periodBounds(for: period, anchor: candidate, calendar: calendar).end > oldestDay else {
            return nil
        }
        return candidate
    }

    private static func periodBounds(for period: StatsPeriod, anchor: Date, calendar: Calendar) -> DateInterval {
        var calendar = calendar
        calendar.firstWeekday = 2
        switch period {
        case .today: return calendar.dateInterval(of: .day, for: anchor)!
        case .week: return calendar.dateInterval(of: .weekOfYear, for: anchor)!
        case .month: return calendar.dateInterval(of: .month, for: anchor)!
        case .year:
            let day = calendar.dateInterval(of: .day, for: anchor)!
            let start = calendar.date(byAdding: .day, value: -364, to: day.start) ?? day.start
            return DateInterval(start: start, end: day.end)
        }
    }

    private static func isVisible(start: Date, end: Date, from lower: Date, through upper: Date) -> Bool {
        guard lower < upper else { return false }
        if start == end { return start >= lower && start < upper }
        return start < upper && end > lower
    }

    private static func clipped(start: Date, end: Date, from lower: Date, through upper: Date) -> DateInterval? {
        let start = max(start, lower)
        let end = min(end, upper)
        return start < end ? DateInterval(start: start, end: end) : nil
    }
}
