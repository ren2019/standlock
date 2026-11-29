import Foundation
import StandLockCore

/// The durable state of ordinary break tracking at one coordinator boundary.
public struct BreakTrackingSnapshot: Codable, Sendable {
    public let history: BreakHistory
    public let statistics: BreakStatistics
    public let enforcement: EnforcementState
    public let enforcementDay: Date

    public init(history: BreakHistory, statistics: BreakStatistics,
                enforcement: EnforcementState, enforcementDay: Date) {
        self.history = history
        self.statistics = statistics
        self.enforcement = enforcement
        self.enforcementDay = enforcementDay
    }
}
