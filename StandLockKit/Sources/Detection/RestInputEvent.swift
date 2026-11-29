import Foundation

public enum RestInputEvent: Sendable, Equatable {
    case available(at: Date)
    case unavailable(at: Date)
    case candidate(at: Date, expiresAt: Date)
    case returned(at: Date)
    case estimatedReturn(earliest: Date, latest: Date)
    case rejected(at: Date)
}
