import Foundation

public struct RestInterval: Codable, Equatable, Sendable, Identifiable {
    public enum Evidence: String, Codable, Sendable {
        case inputEstimate
        case fullscreen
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
    }

    public let id: UUID
    public let scheduleID: UUID?
    public let start: Date
    public let end: Date
    public let startEvidence: Evidence
    public let endEvidence: Evidence
    public let observedFrom: Date?
    public let observedUntil: Date?
    public let outcome: Outcome?
    public let isReminderOnly: Bool?
    public internal(set) var correction: Correction?

    public init(id: UUID = UUID(), scheduleID: UUID? = nil, start: Date, end: Date,
                startEvidence: Evidence, endEvidence: Evidence,
                observedFrom: Date? = nil, observedUntil: Date? = nil, outcome: Outcome? = nil,
                isReminderOnly: Bool? = nil) {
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
    }

    public var recordedRange: DateInterval? {
        switch correction {
        case .bounds(let start, let end):
            return start < end ? DateInterval(start: start, end: end) : nil
        case .excluded:
            return nil
        case nil:
            guard isReminderOnly != true else { return nil }
            let hasObservedTime = isObservedFullscreen
            guard hasObservedTime || (startEvidence != .unknown && startEvidence != .interruption
                && endEvidence != .unknown && endEvidence != .interruption) else { return nil }
            return start < end ? DateInterval(start: start, end: end) : nil
        }
    }

    public var displayedBounds: (start: Date, end: Date) {
        if case let .bounds(start, end) = correction { return (start, end) }
        return (start, end)
    }

    private var isObservedFullscreen: Bool {
        if let observedFrom, let observedUntil, observedFrom < observedUntil { return true }
        return startEvidence == .fullscreen || endEvidence == .fullscreen
    }
}
