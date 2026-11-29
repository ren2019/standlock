import Foundation
import Scheduling
import StandLockCore

struct OrdinaryWorkTimeline {
    enum Coverage: Equatable {
        case inactive
        case flexible
        case fixed([Schedule], Calendar)

        func includes(_ date: Date) -> Bool {
            switch self {
            case .inactive:
                return false
            case .flexible:
                return true
            case .fixed(let schedules, let calendar):
                return schedules.contains { ScheduleEvaluator.isWithinActiveWindow($0, at: date, calendar: calendar) }
            }
        }

        func nextBoundary(after date: Date) -> Date? {
            guard case .fixed(let schedules, let calendar) = self else { return nil }
            var next = calendar.dateInterval(of: .day, for: date)?.end
            func consider(_ candidate: Date?) {
                guard let candidate, candidate > date else { return }
                next = min(next ?? candidate, candidate)
            }

            consider(calendar.timeZone.nextDaylightSavingTimeTransition(after: date))
            let minutes = Set(schedules.flatMap(\.windows).flatMap {
                [$0.startHour * 60 + $0.startMinute, $0.endHour * 60 + $0.endMinute]
            })
            for minute in minutes where (0..<1440).contains(minute) {
                let components = DateComponents(hour: minute / 60, minute: minute % 60, second: 0)
                consider(calendar.nextDate(after: date, matching: components, matchingPolicy: .strict,
                                           repeatedTimePolicy: .first))
                consider(calendar.nextDate(after: date, matching: components, matchingPolicy: .strict,
                                           repeatedTimePolicy: .last))
            }
            return next
        }
    }

    private static let checkpointInterval: TimeInterval = 60
    private var coverage: Coverage = .inactive
    private var nextWindowBoundary: Date?
    private(set) var active: WorkInterval?

    var nextObservationAt: Date? {
        let checkpoint = active?.knownThrough.addingTimeInterval(Self.checkpointInterval)
        switch (nextWindowBoundary, checkpoint) {
        case (let window?, let checkpoint?): return min(window, checkpoint)
        case (let window?, nil): return window
        case (nil, let checkpoint?): return checkpoint
        case (nil, nil): return nil
        }
    }

    mutating func observe(at now: Date, coverage newCoverage: Coverage) -> [WorkInterval] {
        var changes: [WorkInterval] = []
        while let boundary = nextWindowBoundary, boundary < now {
            if let change = transition(toWork: coverage.includes(boundary), at: boundary) {
                changes.append(change)
            }
            nextWindowBoundary = coverage.nextBoundary(after: boundary)
        }

        if coverage != newCoverage || nextWindowBoundary == now {
            coverage = newCoverage
            nextWindowBoundary = coverage.nextBoundary(after: now)
        }
        if let change = transition(toWork: coverage.includes(now), at: now) {
            changes.append(change)
        } else if let active, now.timeIntervalSince(active.knownThrough) >= Self.checkpointInterval {
            let checkpoint = WorkInterval(id: active.id, start: active.start, knownThrough: now, isOpen: true)
            self.active = checkpoint
            changes.append(checkpoint)
        }
        return changes
    }

    func projecting(at now: Date) -> [WorkInterval] {
        var copy = self
        var changes = copy.observe(at: now, coverage: coverage)
        if let active = copy.active, active.start <= now {
            changes.append(WorkInterval(id: active.id, start: active.start,
                                        knownThrough: max(active.knownThrough, now), isOpen: true))
        }
        return changes
    }

    private mutating func transition(toWork isWorking: Bool, at date: Date) -> WorkInterval? {
        switch (isWorking, active) {
        case (true, nil):
            let entry = WorkInterval(start: date, knownThrough: date, isOpen: true)
            active = entry
            return entry
        case (false, let active?):
            self.active = nil
            return WorkInterval(id: active.id, start: active.start,
                                knownThrough: max(active.start, date), isOpen: false)
        default:
            return nil
        }
    }
}
