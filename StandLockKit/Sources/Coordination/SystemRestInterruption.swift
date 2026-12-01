import Foundation
import Detection
import StandLockCore

struct SystemRestInterruption: Sendable {
    enum Cause: Hashable, Sendable { case sleep, screenLock }

    struct Lock: Sendable {
        var id = UUID()
        let start: Date
        var end: Date?
    }

    struct Round: Sendable {
        enum Phase: Sendable {
            case showing(BreakEvent, RestPresentation?)
            case postponed(eligibleFrom: Date, count: Int, slot: Date?)
        }

        let round: ScheduledRestRound
        let schedule: Schedule
        let phase: Phase
        let usesIdleCredit: Bool
        let windowEnd: Date?
        var invalidatedAt: Date?

        var presentation: (BreakEvent, RestPresentation?)? {
            if case .showing(let event, let rest) = phase { return (event, rest) }
            return nil
        }
    }

    private struct Boundaries: Sendable {
        var starts: [Date: UUID] = [:]
        var ends: Set<Date> = []

        var intervals: [Lock] {
            var known: [Lock] = []
            var open: Lock?
            for date in Set(starts.keys).union(ends).sorted() {
                if open == nil, let id = starts[date] { open = Lock(id: id, start: date) }
                if ends.contains(date), var interval = open {
                    interval.end = date
                    known.append(interval)
                    open = nil
                }
            }
            if let open { known.append(open) }
            return known
        }
    }

    private var boundaries: [Cause: Boundaries] = [:]

    var closedAt: Date?
    var round: Round?
    var prefix: ScreenLockRestPrefix?
    let interruptedObservation: RestObservation?
    let observationOwner: ScheduledRestRound?
    var pomodoroPeriods: [DateInterval] = []
    var pomodoroSince: Date?
    var firstReturn: (earliest: Date, latest: Date)?
    var waitsForDelivery = false

    init(cause: Cause, at date: Date, round: Round?, observation: RestObservation?,
         observationOwner: ScheduledRestRound?, pomodoroSince: Date?) {
        self.round = round
        interruptedObservation = observation
        self.observationOwner = observationOwner
        if let (_, presentation) = round?.presentation {
            prefix = presentation?.lockPrefix
        } else {
            prefix = observation.map(ScreenLockRestPrefix.init(observation:))
        }
        self.pomodoroSince = pomodoroSince
        observe(cause, started: true, at: date)
    }

    mutating func observe(_ cause: Cause, started: Bool, at date: Date) {
        if started {
            if boundaries[cause]?.starts[date] == nil { boundaries[cause, default: Boundaries()].starts[date] = UUID() }
        } else {
            boundaries[cause, default: Boundaries()].ends.insert(date)
        }
    }

    var locks: [Lock] { boundaries[.screenLock]?.intervals ?? [] }

    private var intervals: [Lock] { boundaries.values.flatMap(\.intervals) }
    var start: Date { intervals.map(\.start).min() ?? .distantPast }

    mutating func closeIfClear() -> Bool {
        let spans = intervals
        guard spans.allSatisfy({ $0.end != nil }) else { return false }
        closedAt = spans.compactMap(\.end).max()
        return closedAt != nil
    }

    var directLockStart: Date? {
        guard let first = locks.first, first.start == start,
              !pomodoroPeriods.contains(where: { $0.start <= first.start && $0.end >= first.start }),
              pomodoroSince.map({ $0 > first.start }) ?? true else { return nil }
        return first.start
    }

    var prefixCutoff: Date? {
        guard let lockStart = directLockStart else { return nil }
        return round?.presentation?.1?.shownAt ?? lockStart
    }

    func verdictDeadline(after now: Date) -> Date? {
        guard let lockStart = directLockStart, let cutoff = prefixCutoff, let prefix else { return nil }
        let delivery = lockStart + RestInputMonitor.maximumDeliveryDelay
        if waitsForDelivery, now < delivery { return delivery }
        let limit = lockStart + RestInputMonitor.maximumVerdictDelay
        return prefix.deadlines(through: cutoff).map { min($0, limit) }.filter { $0 > now }.max()
    }

    func ordinaryLocks(through limit: Date) -> [DateInterval] {
        let excluded = pomodoroPeriods + (pomodoroSince.flatMap { start in
            start < limit ? DateInterval(start: start, end: limit) : nil
        }.map { [$0] } ?? [])
        return locks.compactMap { lock -> DateInterval? in
            let end = min(lock.end ?? limit, limit)
            return lock.start < end ? DateInterval(start: lock.start, end: end) : nil
        }.flatMap { $0.excluding(excluded) }
    }
}

struct ScreenLockRestPrefix: Sendable {
    let id = UUID()
    let continuousFrom: Date
    var returned: [Date: Date] = [:]
    var candidateByExpiry: [Date: Date]
    var coverage: [Date: Bool] = [:]

    init(observation: RestObservation) {
        continuousFrom = observation.quietSince
        candidateByExpiry = observation.candidate.map { [$0.expiresAt: $0.at] } ?? [:]
    }

    mutating func observe(_ event: RestInputEvent, through cutoff: Date) {
        switch event {
        case .candidate(let at, let expiresAt) where at <= cutoff:
            if returned[at] == nil { candidateByExpiry[expiresAt] = min(candidateByExpiry[expiresAt] ?? at, at) }
        case .rejected(let at):
            candidateByExpiry = candidateByExpiry.filter { $0.value != at }
        case .returned(let at):
            confirm(earliest: at, latest: at, through: cutoff)
        case .estimatedReturn(let earliest, let latest):
            confirm(earliest: earliest, latest: latest, through: cutoff)
        case .unavailable(let at) where at >= continuousFrom && at < cutoff:
            coverage[at] = false
        case .available(let at) where at >= continuousFrom && at < cutoff:
            coverage[at] = true
        default:
            break
        }
    }

    private mutating func confirm(earliest: Date, latest: Date, through cutoff: Date) {
        guard earliest <= latest, latest >= continuousFrom, earliest <= cutoff else { return }
        returned[earliest] = max(returned[earliest] ?? latest, latest)
        candidateByExpiry = candidateByExpiry.filter { $0.value != earliest }
    }

    private func latestCoverage(through cutoff: Date) -> (key: Date, value: Bool)? {
        coverage.filter { $0.key < cutoff }.max { $0.key < $1.key }
    }

    private func confirmedStart(through cutoff: Date) -> Date {
        let lastCoverageChange = latestCoverage(through: cutoff)
        if lastCoverageChange?.value == false { return cutoff }
        let boundary = max(continuousFrom, lastCoverageChange?.key ?? continuousFrom)
        let lastReturn = returned.filter { $0.key <= cutoff }.values.max() ?? boundary
        return min(cutoff, max(boundary, lastReturn))
    }

    func deadlines(through cutoff: Date) -> [Date] {
        let start = latestCoverage(through: cutoff)?.value == false ? continuousFrom : confirmedStart(through: cutoff)
        return candidateByExpiry.filter { $0.value > start && $0.value <= cutoff }.map(\.key)
    }

    func start(through cutoff: Date) -> Date {
        let confirmed = confirmedStart(through: cutoff)
        return max(confirmed, candidateByExpiry.values.filter { $0 <= cutoff }.max() ?? confirmed)
    }
}

struct SystemRestState: Sendable {
    struct Closed: Sendable {
        let span: DateInterval
        var locks: [SystemRestInterruption.Lock]
        var lateLock: Date?
        var earlyUnlock: Date?
        var pomodoro: [DateInterval]
    }

    var active: SystemRestInterruption?
    var settling: [SystemRestInterruption] = []
    var closed: [Closed] = []
    var publishedPrefixes: [RestInterval] = []
    var pauses: [DateInterval] = []
    var pausedUntil: Date?

    mutating func discardLaterCopies(of roundID: UUID) {
        if active?.round?.round.id == roundID { active?.round = nil }
        for index in settling.indices where settling[index].round?.round.id == roundID {
            settling[index].round = nil
        }
    }
}

extension DateInterval {
    func excluding(_ intervals: [DateInterval]) -> [DateInterval] {
        var cursor = start
        var remaining: [DateInterval] = []
        for interval in intervals.sorted(by: { $0.start < $1.start }) where interval.end > cursor && interval.start < end {
            if cursor < interval.start { remaining.append(DateInterval(start: cursor, end: interval.start)) }
            cursor = max(cursor, interval.end)
        }
        if cursor < end { remaining.append(DateInterval(start: cursor, end: end)) }
        return remaining
    }
}
