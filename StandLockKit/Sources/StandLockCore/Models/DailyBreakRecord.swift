import Foundation

public struct DailyBreakRecord: Codable, Sendable, Identifiable, Equatable {
    public var id: String { dateKey }
    public let dateKey: String
    public var breaksCompleted: Int
    public var breaksSkipped: Int
    public var breaksEscaped: Int
    public var breaksDeferred: Int?
    /// Frozen estimate inherited from releases that did not record rest intervals.
    public var totalBreakDuration: TimeInterval
    public var pomodoroBreakSeconds: TimeInterval?
    public var hadActiveSchedule: Bool
    /// Optional so history saved before Pomodoro still decodes; nil means no session that day.
    public var pomodoroTallies: PomodoroTallies?

    public init(
        dateKey: String,
        breaksCompleted: Int = 0,
        breaksSkipped: Int = 0,
        breaksEscaped: Int = 0,
        totalBreakDuration: TimeInterval = 0,
        hadActiveSchedule: Bool = true,
        pomodoroTallies: PomodoroTallies? = nil
    ) {
        self.dateKey = dateKey
        self.breaksCompleted = breaksCompleted
        self.breaksSkipped = breaksSkipped
        self.breaksEscaped = breaksEscaped
        self.totalBreakDuration = totalBreakDuration
        self.hadActiveSchedule = hadActiveSchedule
        self.pomodoroTallies = pomodoroTallies
    }

    public var totalBreaks: Int { breaksCompleted + breaksSkipped + breaksEscaped }

    mutating func merge(_ stats: BreakStatistics, priorDayCompletions: Int = 0, priorDaySkips: Int = 0,
                        hasActiveSchedule: Bool) {
        breaksCompleted = max(breaksCompleted, stats.breaksCompleted + priorDayCompletions)
        breaksSkipped = max(breaksSkipped, stats.breaksSkipped + priorDaySkips)
        breaksEscaped = max(breaksEscaped, stats.breaksEscaped)
        if stats.breaksDeferred > 0 {
            breaksDeferred = max(breaksDeferred ?? 0, stats.breaksDeferred)
        }
        if let seconds = stats.pomodoroBreakSeconds {
            pomodoroBreakSeconds = max(pomodoroBreakSeconds ?? 0, seconds)
        }
        if let tallies = stats.pomodoroTallies {
            pomodoroTallies = pomodoroTallies?.maximum(with: tallies) ?? tallies
        }
        self.hadActiveSchedule = self.hadActiveSchedule || hasActiveSchedule
    }

    public static func dateKey(from date: Date) -> String {
        dateKey(from: date, timeZone: .current)
    }

    public static func dateKey(from date: Date, timeZone: TimeZone) -> String {
        keyStyle(timeZone: timeZone).format(date)
    }

    public static func date(from dateKey: String) -> Date? {
        date(from: dateKey, timeZone: .current)
    }

    public static func date(from dateKey: String, timeZone: TimeZone) -> Date? {
        try? keyStyle(timeZone: timeZone).parse(dateKey)
    }

    private static func keyStyle(timeZone: TimeZone) -> Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(dateSeparator: .dash, timeZone: timeZone).year().month().day()
    }
}
