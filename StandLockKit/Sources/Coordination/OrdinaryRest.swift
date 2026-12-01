import Foundation
import StandLockCore

struct ScheduledRestRound: Sendable {
    let id = UUID()
    let scheduleID: UUID
    let dueAt: Date
    let workStartedAt: Date
    let target: TimeInterval
}

struct RestRoundInteraction {
    struct Reminder {
        let dueAt: Date
        let processingAt: Date
    }

    let id = UUID()
    let roundID: UUID
    let pressedAt: Date
    var reminder: Reminder?
}

struct ConfirmedRestReturn {
    let round: ScheduledRestRound
    let schedule: Schedule
    let observation: RestObservation
    let at: Date
    let completedAt: Date
}

struct RestReturnCandidate: Sendable {
    let at: Date
    let expiresAt: Date
}

struct RestObservation: Sendable {
    var id = UUID()
    var quietSince: Date
    var candidate: RestReturnCandidate?
}

struct RestObservationBoundary: Sendable {
    let at: Date
    let observation: RestObservation?
}

struct DeferredRestRollover {
    let date: Date
    let dayStart: Date
    var waitsForDelivery: Bool
}

struct DeferredExplicitRestLog {
    let observation: RestObservation
    let owner: ScheduledRestRound?
    let cutoff: Date
    let outcome: RestInterval.Outcome?
    var candidateAt: Date?
    var interruptedAt: Date?
}

struct RestPresentation: Sendable {
    let id = UUID()
    let start: Date
    let shownAt: Date
    let scheduleID: UUID
    var lockPrefix: ScreenLockRestPrefix?

    func interval(endingAt end: Date, evidence: RestInterval.Evidence, outcome: RestInterval.Outcome?,
                  isReminderOnly: Bool, startingAt: Date? = nil) -> RestInterval {
        let start = startingAt ?? self.start
        return RestInterval(id: id, scheduleID: scheduleID, start: start, end: end,
                     startEvidence: start < shownAt ? .inputEstimate : .fullscreen, endEvidence: evidence,
                     observedFrom: shownAt, observedUntil: end, outcome: outcome, isReminderOnly: isReminderOnly ? true : nil)
    }
}

/// A completed round whose next work block still needs a return input. Its pending interval
/// belongs to the completed round even when a restart or day change clears the schedule counters.
public struct RestReturnWait: Codable, Sendable {
    public let roundID: UUID
    public let scheduleID: UUID
    public let completedAt: Date
    var pendingInterval: RestInterval?
    var tailDeadline: Date?
}
