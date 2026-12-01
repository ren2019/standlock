import Foundation
import Detection
import StandLockCore

struct SystemRestInterruption: Sendable {
    enum Cause: Hashable, Sendable { case sleep, screenLock }

    struct Lock: Sendable {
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

    fileprivate struct Boundaries: Sendable {
        var starts: Set<Date> = []
        var ends: Set<Date> = []

        mutating func observe(started: Bool, at date: Date) {
            if started {
                starts.insert(date)
            } else {
                ends.insert(date)
            }
        }

        var intervals: [Lock] {
            var known: [Lock] = []
            var open: Lock?
            for date in starts.union(ends).sorted() {
                if open == nil, starts.contains(date) { open = Lock(start: date) }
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
    private(set) var interruptedObservation: RestObservation?
    let preInterruptionBoundaries: [RestObservationBoundary]
    var returnsWhileSuspended: [Date: Date] = [:]
    let observationOwner: ScheduledRestRound?
    var pomodoroPeriods: [DateInterval] = []
    var pomodoroSince: Date?
    var firstReturn: (earliest: Date, latest: Date)?
    var waitsForDelivery = false

    init(cause: Cause, at date: Date, round: Round?, observation: RestObservation?,
         observationOwner: ScheduledRestRound?, recentBoundaries: [RestObservationBoundary], pomodoroSince: Date?) {
        self.round = round
        interruptedObservation = observation
        self.observationOwner = observationOwner
        preInterruptionBoundaries = recentBoundaries
        if let (_, presentation) = round?.presentation {
            prefix = presentation?.lockPrefix
        } else {
            prefix = ScreenLockRestPrefix(observation: observation)
        }
        self.pomodoroSince = pomodoroSince
        observe(cause, started: true, at: date)
    }

    mutating func observe(_ cause: Cause, started: Bool, at date: Date) {
        boundaries[cause, default: Boundaries()].observe(started: started, at: date)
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

    mutating func updatePreInterruptionObservation() {
        guard round?.presentation == nil else { return }
        let prior = preInterruptionBoundaries.last(where: { $0.at <= start })?.observation
        interruptedObservation = prior
        prefix?.rewind(to: prior)
    }

    func closedSnapshot(at date: Date) -> SystemRestState.Closed {
        .init(span: DateInterval(start: start, end: date), boundaries: boundaries,
              pomodoro: pomodoroPeriods)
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
    private var continuousFrom: Date?
    var returned: [Date: Date] = [:]
    var candidateByExpiry: [Date: Date]
    var rejectedCandidates: Set<Date> = []
    var coverage: [Date: Bool] = [:]

    init(observation: RestObservation?) {
        continuousFrom = observation?.quietSince
        candidateByExpiry = observation?.candidate.map { [$0.expiresAt: $0.at] } ?? [:]
    }

    mutating func rewind(to observation: RestObservation?) {
        continuousFrom = observation?.quietSince
        if let candidate = observation?.candidate, returned[candidate.at] == nil,
           !rejectedCandidates.contains(candidate.at) {
            candidateByExpiry[candidate.expiresAt] = min(candidateByExpiry[candidate.expiresAt] ?? candidate.at,
                                                        candidate.at)
        }
    }

    mutating func observe(_ event: RestInputEvent, through cutoff: Date) {
        switch event {
        case .candidate(let at, let expiresAt) where at <= cutoff:
            if returned[at] == nil, !rejectedCandidates.contains(at) {
                candidateByExpiry[expiresAt] = min(candidateByExpiry[expiresAt] ?? at, at)
            }
        case .rejected(let at):
            rejectedCandidates.insert(at)
            candidateByExpiry = candidateByExpiry.filter { $0.value != at }
        case .returned(let at):
            confirm(earliest: at, latest: at, through: cutoff)
        case .estimatedReturn(let earliest, let latest):
            confirm(earliest: earliest, latest: latest, through: cutoff)
        case .unavailable(let at) where at < cutoff:
            coverage[at] = false
        case .available(let at) where at < cutoff:
            coverage[at] = true
        default:
            break
        }
    }

    private mutating func confirm(earliest: Date, latest: Date, through cutoff: Date) {
        guard earliest <= latest, earliest <= cutoff else { return }
        returned[earliest] = max(returned[earliest] ?? latest, latest)
        candidateByExpiry = candidateByExpiry.filter { $0.value != earliest }
    }

    private func latestCoverage(through cutoff: Date) -> (key: Date, value: Bool)? {
        coverage.filter { (continuousFrom ?? .distantPast) <= $0.key && $0.key < cutoff }
            .max { $0.key < $1.key }
    }

    private func confirmedStart(through cutoff: Date) -> Date {
        let lastCoverageChange = latestCoverage(through: cutoff)
        if lastCoverageChange?.value == false { return cutoff }
        guard let boundary = lastCoverageChange?.key ?? continuousFrom else { return cutoff }
        let lastReturn = returned.filter { $0.key <= cutoff }.values.max() ?? boundary
        return min(cutoff, max(boundary, lastReturn))
    }

    func deadlines(through cutoff: Date) -> [Date] {
        let start = latestCoverage(through: cutoff)?.value == false
            ? continuousFrom ?? cutoff : confirmedStart(through: cutoff)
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
        fileprivate let boundaries: [SystemRestInterruption.Cause: SystemRestInterruption.Boundaries]
        fileprivate let pomodoro: [DateInterval]
        private var lateScreenBoundaries: SystemRestInterruption.Boundaries?
        private struct RecordedLock: Sendable {
            let firstStart: Date
            let firstEnd: Date
            var interval: RestInterval

            init(_ interval: RestInterval) {
                firstStart = interval.start
                firstEnd = interval.end
                self.interval = interval
            }
        }

        private var recorded: [UUID: RecordedLock] = [:]

        fileprivate init(
            span: DateInterval, boundaries: [SystemRestInterruption.Cause: SystemRestInterruption.Boundaries],
            pomodoro: [DateInterval]
        ) {
            self.span = span
            self.boundaries = boundaries
            self.pomodoro = pomodoro
            lateScreenBoundaries = boundaries[.screenLock]
        }

        func hasStart(_ cause: SystemRestInterruption.Cause, at date: Date) -> Bool {
            boundaries[cause]?.starts.contains(date) == true
        }

        mutating func recordScreenBoundary(started: Bool, at date: Date) -> [RestInterval] {
            var observed = lateScreenBoundaries ?? SystemRestInterruption.Boundaries()
            observed.observe(started: started, at: date)
            lateScreenBoundaries = observed
            return refreshScreenHistory()
        }

        mutating func refreshScreenHistory() -> [RestInterval] {
            let segments = (lateScreenBoundaries?.intervals ?? []).flatMap { lock -> [RestInterval] in
                guard let end = lock.end, lock.start < end else { return [] }
                return DateInterval(start: lock.start, end: end).excluding(pomodoro).map { segment in
                    RestInterval(start: segment.start, end: segment.end,
                        startEvidence: segment.start == lock.start ? .screenLocked : .pomodoroBoundary,
                        endEvidence: segment.end == end ? .screenUnlocked : .pomodoroBoundary)
                }
            }
            var unused = recorded
            var matchedIDs: [Date: UUID] = [:]
            let boundaries: [(KeyPath<RecordedLock, Date>, KeyPath<RestInterval, Date>)] = [
                (\.firstStart, \.start), (\.firstEnd, \.end), (\.interval.start, \.start), (\.interval.end, \.end)
            ]
            for (priorBoundary, observedBoundary) in boundaries {
                for segment in segments where matchedIDs[segment.start] == nil {
                    if let match = unused.values.first(where: {
                        $0[keyPath: priorBoundary] == segment[keyPath: observedBoundary]
                    }) {
                        let id = match.interval.id
                        matchedIDs[segment.start] = id
                        unused.removeValue(forKey: id)
                    }
                }
            }
            var changes = segments.compactMap { segment -> RestInterval? in
                let revised = RestInterval(id: matchedIDs[segment.start] ?? segment.id,
                    start: segment.start, end: segment.end,
                    startEvidence: segment.startEvidence, endEvidence: segment.endEvidence)
                return recorded[revised.id]?.interval == revised ? nil : revised
            }
            for previous in unused.values.map(\.interval) where previous.start < previous.end {
                changes.append(RestInterval(id: previous.id, start: previous.start, end: previous.start,
                    startEvidence: previous.startEvidence, endEvidence: previous.endEvidence))
            }
            for change in changes {
                recorded[change.id, default: RecordedLock(change)].interval = change
            }
            return changes
        }
    }

    var active: SystemRestInterruption?
    var settling: [SystemRestInterruption] = []
    var closed: [Closed] = []
    var publishedPrefixes: [RestInterval] = []
    var pauses: [DateInterval] = []
    var pausedUntil: Date?
    var explicitResumeAt: Date?

    mutating func invalidateRounds(except enabled: Set<UUID>, at date: Date) {
        if let round = active?.round, !enabled.contains(round.schedule.id) {
            active?.round?.invalidatedAt = round.invalidatedAt ?? date
        }
        for index in settling.indices {
            if let round = settling[index].round, !enabled.contains(round.schedule.id) {
                settling[index].round?.invalidatedAt = round.invalidatedAt ?? date
            }
        }
    }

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
