import Foundation

public enum StatsPeriod: String, CaseIterable, Identifiable, Sendable {
    case today = "Today"
    case week = "Week"
    case month = "Month"
    case year = "Year"

    public var id: Self { self }
}

public struct AggregateStats: Equatable, Sendable {
    public let totalCompleted: Int
    public let totalSkipped: Int
    public let totalEscaped: Int
    public let completionRate: Double
    public let currentStreak: Int
    public let bestStreak: Int
    public let recordedBreakTime: TimeInterval
    public let legacyEstimatedBreakTime: TimeInterval
    public let pomodoroEstimatedBreakTime: TimeInterval
    public let activeDays: Int
    public let pomodoro: PomodoroTallies

    public var totalBreakTime: TimeInterval { recordedBreakTime + legacyEstimatedBreakTime + pomodoroEstimatedBreakTime }

    public static let empty = AggregateStats(
        totalCompleted: 0, totalSkipped: 0, totalEscaped: 0,
        completionRate: 0, currentStreak: 0, bestStreak: 0,
        recordedBreakTime: 0, legacyEstimatedBreakTime: 0, pomodoroEstimatedBreakTime: 0,
        activeDays: 0, pomodoro: PomodoroTallies()
    )
}

public struct BreakHistory: Codable, Sendable {
    public var records: [String: DailyBreakRecord]
    public var bestStreak: Int
    public private(set) var revision: Int = 0
    public private(set) var intervalTimingBeganAt: Date?
    private var intervals: [UUID: RestInterval] = [:]
    private var workIntervals: [UUID: WorkInterval] = [:]
    private var inputObservationGaps: [UUID: InputObservationGap] = [:]
    /// Settlements written after the live counters moved to another day.
    private var priorDayCompletions: [String: Set<UUID>] = [:]
    private var priorDaySkips: [String: Set<UUID>] = [:]
    /// Weekdays at least one enabled schedule runs on. A past day without a record is only a
    /// missed day if a break could have been due on it; the app sets this from its schedules.
    /// Not persisted, like `revision`.
    public var scheduledWeekdays: Set<Weekday> = Set(Weekday.allCases) {
        // Lets a cached Statistics view see a schedule change without waiting for the next break.
        didSet { if scheduledWeekdays != oldValue { revision += 1 } }
    }

    private enum CodingKeys: String, CodingKey {
        case records, bestStreak, intervalTimingBeganAt, intervals, priorDayCompletions, priorDaySkips
        case workIntervals, inputObservationGaps
    }

    public init() {
        records = [:]
        bestStreak = 0
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        records = try values.decode([String: DailyBreakRecord].self, forKey: .records)
        bestStreak = try values.decode(Int.self, forKey: .bestStreak)
        intervalTimingBeganAt = try values.decodeIfPresent(Date.self, forKey: .intervalTimingBeganAt)
        intervals = try values.decodeIfPresent([UUID: RestInterval].self, forKey: .intervals) ?? [:]
        workIntervals = try values.decodeIfPresent([UUID: WorkInterval].self, forKey: .workIntervals) ?? [:]
        inputObservationGaps = try values.decodeIfPresent([UUID: InputObservationGap].self, forKey: .inputObservationGaps) ?? [:]
        priorDayCompletions = try values.decodeIfPresent([String: Set<UUID>].self, forKey: .priorDayCompletions) ?? [:]
        priorDaySkips = try values.decodeIfPresent([String: Set<UUID>].self, forKey: .priorDaySkips) ?? [:]
    }

    public func record(for dateKey: String) -> DailyBreakRecord? {
        records[dateKey]
    }

    public func records(in range: ClosedRange<String>) -> [DailyBreakRecord] {
        records.values
            .filter { range.contains($0.dateKey) }
            .sorted { $0.dateKey < $1.dateKey }
    }

    public mutating func upsert(_ record: DailyBreakRecord) {
        records[record.dateKey] = record
        let streak = currentStreak(referenceDate: DailyBreakRecord.date(from: record.dateKey) ?? Date())
        if streak > bestStreak {
            bestStreak = streak
        }
        revision += 1
    }

    public mutating func restoreAtLaunch(at now: Date, savedStatistics: BreakStatistics?,
                                         hasActiveSchedule: Bool, averageBreakDuration: TimeInterval) -> BreakStatistics {
        enableIntervalTiming(at: now, legacyStatistics: savedStatistics,
                             hasActiveSchedule: hasActiveSchedule, averageBreakDuration: averageBreakDuration)
        closeInterruptedObservations()
        if let cutoff = Calendar.current.date(byAdding: .day, value: -400, to: now) {
            pruneOlderThan(DailyBreakRecord.dateKey(from: cutoff))
        }

        var stats = savedStatistics ?? BreakStatistics(date: now)
        stats.resetWeeklyIfNeeded(currentDate: now)
        stats.resetDailyIfNeeded(currentDate: now)
        return restoringLiveCounters(stats)
    }

    private mutating func closeInterruptedObservations() {
        for interval in workIntervals.values where interval.isOpen {
            recordWorkInterval(WorkInterval(id: interval.id, start: interval.start,
                                            knownThrough: interval.knownThrough, isOpen: false))
        }
        for gap in inputObservationGaps.values where gap.end == nil {
            recordInputObservationGap(InputObservationGap(id: gap.id, start: gap.start, end: gap.knownThrough ?? gap.start))
        }
    }

    /// Reconciles the original live snapshot before it is reset for the current day.
    @discardableResult
    public mutating func enableIntervalTiming(at cutoff: Date, legacyStatistics: BreakStatistics?,
                                              hasActiveSchedule: Bool, averageBreakDuration: TimeInterval) -> Bool {
        guard intervalTimingBeganAt == nil else { return false }
        intervalTimingBeganAt = cutoff
        revision += 1
        guard let stats = legacyStatistics, stats.hasDailyActivity else { return true }
        let key = DailyBreakRecord.dateKey(from: stats.date)
        var record = records[key] ?? DailyBreakRecord(dateKey: key, hadActiveSchedule: hasActiveSchedule)
        let addedCompletions = max(0, stats.breaksCompleted - record.breaksCompleted)
        record.totalBreakDuration += Double(addedCompletions) * averageBreakDuration
        record.merge(stats, hasActiveSchedule: hasActiveSchedule)
        upsert(record)
        return true
    }

    /// Keeps a saved history update when the app stopped before writing the live snapshot.
    public func restoringLiveCounters(_ stats: BreakStatistics) -> BreakStatistics {
        let key = DailyBreakRecord.dateKey(from: stats.date)
        guard let record = records[key] else { return stats }
        var restored = stats
        restored.breaksCompleted = max(stats.breaksCompleted, record.breaksCompleted - (priorDayCompletions[key]?.count ?? 0))
        restored.breaksSkipped = max(stats.breaksSkipped, record.breaksSkipped - (priorDaySkips[key]?.count ?? 0))
        restored.breaksEscaped = max(stats.breaksEscaped, record.breaksEscaped)
        restored.breaksDeferred = max(stats.breaksDeferred, record.breaksDeferred ?? 0)
        if let seconds = record.pomodoroBreakSeconds {
            restored.pomodoroBreakSeconds = max(stats.pomodoroBreakSeconds ?? 0, seconds)
        }
        if let tallies = record.pomodoroTallies {
            restored.pomodoroTallies = stats.pomodoroTallies?.maximum(with: tallies) ?? tallies
        }
        return restored
    }

    @discardableResult
    public mutating func recordDay(_ stats: BreakStatistics, hasActiveSchedule: Bool) -> Bool {
        guard stats.hasDailyActivity else { return false }
        let dateKey = DailyBreakRecord.dateKey(from: stats.date)
        var record = records[dateKey] ?? DailyBreakRecord(dateKey: dateKey, hadActiveSchedule: hasActiveSchedule)
        record.merge(stats, priorDayCompletions: priorDayCompletions[dateKey]?.count ?? 0,
                     priorDaySkips: priorDaySkips[dateKey]?.count ?? 0,
                     hasActiveSchedule: hasActiveSchedule)
        guard record != records[dateKey] else { return false }
        upsert(record)
        return true
    }

    @discardableResult
    public mutating func recordPriorDayCompletion(roundID: UUID, on date: Date) -> Bool {
        let key = DailyBreakRecord.dateKey(from: date)
        guard priorDaySkips[key]?.contains(roundID) != true,
              priorDayCompletions[key, default: []].insert(roundID).inserted else { return false }
        var record = records[key] ?? DailyBreakRecord(dateKey: key)
        record.breaksCompleted += 1
        record.hadActiveSchedule = true
        upsert(record)
        if let latest = records.keys.max().flatMap(DailyBreakRecord.date(from:)) {
            bestStreak = max(bestStreak, currentStreak(referenceDate: latest))
        }
        return true
    }

    @discardableResult
    public mutating func recordPriorDaySkip(roundID: UUID, on date: Date) -> Bool {
        let key = DailyBreakRecord.dateKey(from: date)
        guard priorDayCompletions[key]?.contains(roundID) != true,
              priorDaySkips[key, default: []].insert(roundID).inserted else { return false }
        var record = records[key] ?? DailyBreakRecord(dateKey: key)
        record.breaksSkipped += 1
        record.hadActiveSchedule = true
        upsert(record)
        return true
    }

    @discardableResult
    public mutating func recordInterval(_ interval: RestInterval) -> Bool {
        guard interval.start <= interval.end else { return false }
        if var existing = intervals[interval.id] {
            guard existing.refineInferredStart(with: interval) ||
                  existing.replaceScreenLockEvidence(with: interval) else { return false }
            intervals[interval.id] = existing
        } else {
            intervals[interval.id] = interval
        }
        revision += 1
        return true
    }

    public var timelineRestIntervals: [RestInterval] { Array(intervals.values) }
    public var timelineWorkIntervals: [WorkInterval] { Array(workIntervals.values) }
    public var timelineInputObservationGaps: [InputObservationGap] { Array(inputObservationGaps.values) }

    @discardableResult
    public mutating func recordWorkInterval(_ interval: WorkInterval) -> Bool {
        guard interval.knownThrough >= interval.start else { return false }
        if let old = workIntervals[interval.id] {
            guard old.start == interval.start, old.isOpen, old != interval,
                  !interval.isOpen || interval.knownThrough >= old.knownThrough else { return false }
        }
        workIntervals[interval.id] = interval
        revision += 1
        return true
    }

    @discardableResult
    public mutating func recordInputObservationGap(_ gap: InputObservationGap) -> Bool {
        guard (gap.end ?? gap.start) >= gap.start,
              (gap.knownThrough ?? gap.start) >= gap.start else { return false }
        if let old = inputObservationGaps[gap.id] {
            guard old.start == gap.start, old.end == nil else { return false }
            if gap.end == nil {
                guard let checkpoint = gap.knownThrough, checkpoint > (old.knownThrough ?? old.start) else {
                    return false
                }
            }
        }
        inputObservationGaps[gap.id] = gap
        revision += 1
        return true
    }

    @discardableResult
    public mutating func correctInterval(id: UUID, with correction: RestInterval.Correction?, now: Date = Date()) -> Bool {
        guard correction?.isValid(at: now) != false,
              var interval = intervals[id], interval.correction != correction else { return false }
        interval.correction = correction
        intervals[id] = interval
        revision += 1
        return true
    }

    public func restIntervals(for period: StatsPeriod, referenceDate: Date = Date()) -> [RestInterval] {
        let window = periodWindow(for: period, referenceDate: referenceDate)
        return intervals.values.filter { interval in
            guard interval.correction != nil || !interval.isObservedScreenLock || interval.start < interval.end else {
                return false
            }
            let bounds = interval.displayedBounds
            return bounds.start < window.end && (bounds.end > window.start || bounds.start == window.start)
        }.sorted { lhs, rhs in
            let left = lhs.displayedBounds.start
            let right = rhs.displayedBounds.start
            return left == right ? lhs.id.uuidString < rhs.id.uuidString : left > right
        }
    }

    /// A session dropped at launch on a later day, counted as abandoned on the day it started.
    /// Its finished focus phases were tallied live that day, so only the abandon is added.
    public func recordingAbandoned(_ session: PomodoroSession) -> BreakHistory {
        let key = DailyBreakRecord.dateKey(from: session.startedAt)
        var record = records[key] ?? DailyBreakRecord(dateKey: key, hadActiveSchedule: false)
        var tallies = record.pomodoroTallies ?? PomodoroTallies()
        tallies.sessionsAbandoned += 1
        record.pomodoroTallies = tallies
        var copy = self
        copy.upsert(record)
        return copy
    }

    /// Returns `true` when records were actually dropped, so the caller can skip a pointless save.
    @discardableResult
    public mutating func pruneOlderThan(_ dateKey: String) -> Bool {
        let before = retainedRecordCount
        records = records.filter { $0.key >= dateKey }
        priorDayCompletions = priorDayCompletions.filter { $0.key >= dateKey }
        priorDaySkips = priorDaySkips.filter { $0.key >= dateKey }
        if let cutoff = DailyBreakRecord.date(from: dateKey) {
            intervals = intervals.filter { max($0.value.end, $0.value.displayedBounds.end) >= cutoff }
            workIntervals = workIntervals.filter { $0.value.isOpen || $0.value.knownThrough >= cutoff }
            inputObservationGaps = inputObservationGaps.filter { ($0.value.end ?? .distantFuture) >= cutoff }
        }
        guard retainedRecordCount != before else { return false }
        revision += 1
        return true
    }

    private var retainedRecordCount: Int {
        records.count + intervals.count + priorDayCompletions.count + priorDaySkips.count
            + workIntervals.count + inputObservationGaps.count
    }

    // MARK: - Streak

    public func currentStreak(referenceDate: Date = Date(), calendar: Calendar = .current) -> Int {
        // Skipped unrecorded days would otherwise walk back forever when no weekday is scheduled.
        guard let oldestKey = records.keys.min() else { return 0 }
        var streak = 0
        var dayOffset = 0

        while true {
            guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: referenceDate) else { break }
            let key = DailyBreakRecord.dateKey(from: day, timeZone: calendar.timeZone)
            if key < oldestKey { break }

            // Pomodoro tallies with no break read as no record, whoever wrote it: a session stopped
            // in focus 1 live, or one dropped at a later launch, which cannot know the schedules.
            if let record = records[key], record.totalBreaks > 0 ||
                (record.pomodoroTallies == nil && record.breaksDeferred == nil) {
                // On a day with no schedule enabled the completed breaks are Pomodoro breaks.
                if record.breaksCompleted >= 1 {
                    streak += 1
                    dayOffset += 1
                    continue
                }
                // A day with no schedule enabled never ends the streak.
                if !record.hadActiveSchedule {
                    dayOffset += 1
                    continue
                }
                break
            }
            let weekday = Weekday(rawValue: calendar.component(.weekday, from: day))
            if dayOffset == 0 || weekday.map({ !scheduledWeekdays.contains($0) }) ?? false {
                dayOffset += 1
                continue
            }
            break
        }
        return streak
    }

    // MARK: - Aggregation

    /// Start of the window a period covers. Week and month are calendar aligned so the totals
    /// match the Monday-Sunday and calendar-month grids the statistics panel draws; year stays
    /// a rolling window because the heatmap is one too.
    private func windowStart(for period: StatsPeriod, referenceDate: Date, calendar: Calendar) -> Date {
        switch period {
        case .today:
            return referenceDate
        case .week:
            let daysFromMonday = (calendar.component(.weekday, from: referenceDate) + 5) % 7
            return calendar.date(byAdding: .day, value: -daysFromMonday, to: referenceDate) ?? referenceDate
        case .month:
            let components = calendar.dateComponents([.year, .month], from: referenceDate)
            return calendar.date(from: components) ?? referenceDate
        case .year:
            return calendar.date(byAdding: .day, value: -364, to: referenceDate) ?? referenceDate
        }
    }

    private func periodWindow(for period: StatsPeriod, referenceDate: Date) -> DateInterval {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: windowStart(for: period, referenceDate: referenceDate, calendar: calendar))
        let end = calendar.dateInterval(of: .day, for: referenceDate)?.end ?? referenceDate
        return DateInterval(start: start, end: end)
    }

    private func recordedTime(in window: DateInterval) -> TimeInterval {
        let segments = intervals.values.compactMap { interval -> DateInterval? in
            guard let bounds = interval.recordedRange else { return nil }
            let start = max(bounds.start, window.start, intervalTimingBeganAt ?? window.start)
            let end = min(bounds.end, window.end)
            return start < end ? DateInterval(start: start, end: end) : nil
        }.sorted { $0.start < $1.start }

        var total: TimeInterval = 0
        var lastEnd = window.start
        for segment in segments where segment.end > lastEnd {
            total += segment.end.timeIntervalSince(max(lastEnd, segment.start))
            lastEnd = segment.end
        }
        return total
    }

    public func aggregateStats(for period: StatsPeriod, referenceDate: Date = Date()) -> AggregateStats {
        let window = periodWindow(for: period, referenceDate: referenceDate)
        let startKey = DailyBreakRecord.dateKey(from: window.start)
        let endKey = DailyBreakRecord.dateKey(from: referenceDate)
        return aggregateStats(records: records(in: startKey...endKey), recordedBreakTime: recordedTime(in: window),
                              referenceDate: referenceDate, calendar: .current)
    }

    func aggregateStats(records: [DailyBreakRecord], recordedBreakTime: TimeInterval,
                        referenceDate: Date, calendar: Calendar) -> AggregateStats {
        var totalCompleted = 0
        var totalSkipped = 0
        var totalEscaped = 0
        var legacyEstimatedBreakTime: TimeInterval = 0
        var pomodoroEstimatedBreakTime: TimeInterval = 0
        var activeDays = 0
        var pomodoro = PomodoroTallies()

        for record in records {
            totalCompleted += record.breaksCompleted
            totalSkipped += record.breaksSkipped
            totalEscaped += record.breaksEscaped
            legacyEstimatedBreakTime += record.totalBreakDuration
            pomodoroEstimatedBreakTime += record.pomodoroBreakSeconds ?? 0
            if record.totalBreaks > 0 { activeDays += 1 }
            if let tallies = record.pomodoroTallies { pomodoro = pomodoro + tallies }
        }

        let total = totalCompleted + totalSkipped + totalEscaped
        let completionRate = total > 0 ? Double(totalCompleted) / Double(total) : 0

        let streak = currentStreak(referenceDate: referenceDate, calendar: calendar)

        return AggregateStats(
            totalCompleted: totalCompleted,
            totalSkipped: totalSkipped,
            totalEscaped: totalEscaped,
            completionRate: completionRate,
            currentStreak: streak,
            bestStreak: bestStreak,
            recordedBreakTime: recordedBreakTime,
            legacyEstimatedBreakTime: legacyEstimatedBreakTime,
            pomodoroEstimatedBreakTime: pomodoroEstimatedBreakTime,
            activeDays: activeDays,
            pomodoro: pomodoro
        )
    }
}
