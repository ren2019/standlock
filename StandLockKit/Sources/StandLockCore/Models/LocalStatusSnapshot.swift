import Foundation

/// The local integration format is versioned independently of the app's internal events.
public struct LocalStatusSnapshot: Encodable, Sendable {
    public enum PlanState: String, Encodable, Sendable {
        case work, postponed, deferred, paused, inactive
        case breakActive = "break"
    }

    public let updatedAt: Date
    public let planState: PlanState
    public let nextBreakAt: Date?
    public let postponeCount: Int
    public let inputIdleSeconds: TimeInterval?
    public let continuousWorkStartedAt: Date?

    public init(updatedAt: Date, planState: PlanState, nextBreakAt: Date?, postponeCount: Int = 0,
                inputIdleSeconds: TimeInterval?, continuousWorkStartedAt: Date? = nil) {
        self.updatedAt = updatedAt
        self.planState = planState
        self.nextBreakAt = nextBreakAt
        self.postponeCount = postponeCount
        self.inputIdleSeconds = inputIdleSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.continuousWorkStartedAt = continuousWorkStartedAt
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, updatedAt, planState, nextBreakAt, postponeCount, inputIdleSeconds, continuousWorkStartedAt
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(2, forKey: .schemaVersion)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(planState, forKey: .planState)
        try container.encode(nextBreakAt, forKey: .nextBreakAt)
        try container.encode(postponeCount, forKey: .postponeCount)
        try container.encode(inputIdleSeconds, forKey: .inputIdleSeconds)
        try container.encode(continuousWorkStartedAt, forKey: .continuousWorkStartedAt)
    }
}
