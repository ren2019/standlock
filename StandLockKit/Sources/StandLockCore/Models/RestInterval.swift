import Foundation

public struct RestInterval: Codable, Equatable, Sendable, Identifiable {
    public enum Evidence: String, Codable, Sendable {
        case inputEstimate
        case fullscreen
        case screenLocked
        case screenUnlocked
        case pomodoroBoundary
        case explicitAction
        case interruption
        case unknown
    }

    public enum Outcome: String, Codable, Sendable {
        case completed
        case skipped
        case escaped
        case deferred
    }

    public enum Correction: Codable, Equatable, Sendable {
        case bounds(start: Date, end: Date)
        case excluded

        public func isValid(at now: Date = Date()) -> Bool {
            if case let .bounds(start, end) = self { return start < end && end <= now }
            return true
        }
    }

    public let id: UUID
    public let scheduleID: UUID?
    public private(set) var start: Date
    public let end: Date
    public let startEvidence: Evidence
    public let endEvidence: Evidence
    public let observedFrom: Date?
    public let observedUntil: Date?
    public let outcome: Outcome?
    public let isReminderOnly: Bool?
    /// Confirmed coverage when the actual end of the rest is still unknown.
    public let knownThrough: Date?
    public internal(set) var correction: Correction?

    public init(id: UUID = UUID(), scheduleID: UUID? = nil, start: Date, end: Date,
                startEvidence: Evidence, endEvidence: Evidence,
                observedFrom: Date? = nil, observedUntil: Date? = nil, outcome: Outcome? = nil,
                isReminderOnly: Bool? = nil, knownThrough: Date? = nil) {
        self.id = id
        self.scheduleID = scheduleID
        self.start = start
        self.end = end
        self.startEvidence = startEvidence
        self.endEvidence = endEvidence
        self.observedFrom = observedFrom
        self.observedUntil = observedUntil
        self.outcome = outcome
        self.isReminderOnly = isReminderOnly
        self.knownThrough = knownThrough
    }

    public var recordedRange: DateInterval? {
        switch correction {
        case .bounds(let start, let end):
            return start < end ? DateInterval(start: start, end: end) : nil
        case .excluded:
            return nil
        case nil:
            guard isReminderOnly != true else { return nil }
            let hasKnownStart = startEvidence != .unknown && startEvidence != .interruption
            let hasKnownEnd = endEvidence != .unknown && endEvidence != .interruption
            if isObservedFullscreen || (hasKnownStart && hasKnownEnd) {
                return start < end ? DateInterval(start: start, end: end) : nil
            }
            guard hasKnownStart, let knownThrough else { return nil }
            let countedEnd = min(end, knownThrough)
            return start < countedEnd ? DateInterval(start: start, end: countedEnd) : nil
        }
    }

    public var displayedBounds: (start: Date, end: Date) {
        if case let .bounds(start, end) = correction { return (start, end) }
        return (start, end)
    }

    mutating func refineInferredStart(with interval: Self) -> Bool {
        guard startEvidence == .inputEstimate, endEvidence == .screenLocked,
              interval.start > start, interval.start <= min(end, observedFrom ?? end) else { return false }
        var unrefined = interval
        unrefined.start = start
        unrefined.correction = correction
        guard unrefined == self else { return false }
        start = interval.start
        return true
    }

    var isObservedScreenLock: Bool {
        (startEvidence == .screenLocked || startEvidence == .pomodoroBoundary)
            && (endEvidence == .screenUnlocked || endEvidence == .pomodoroBoundary)
    }

    mutating func replaceScreenLockEvidence(with interval: Self) -> Bool {
        guard isObservedScreenLock, interval.isObservedScreenLock,
              id == interval.id, start == interval.start || end == interval.end else { return false }
        var updated = interval
        updated.correction = correction
        guard updated != self else { return false }
        self = updated
        return true
    }

    private var isObservedFullscreen: Bool {
        if let observedFrom, let observedUntil, observedFrom < observedUntil { return true }
        return startEvidence == .fullscreen || endEvidence == .fullscreen
    }
}
