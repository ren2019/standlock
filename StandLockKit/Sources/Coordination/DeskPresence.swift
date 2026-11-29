import Foundation

public enum DeskPresence: Equatable, Sendable {
    public enum Evidence: Equatable, Sendable {
        case localInput
        case explicitAction
    }

    case present(at: Date, evidence: Evidence)
    case away(confirmedAt: Date)
    case unknown

    fileprivate var timestamp: Date? {
        switch self {
        case .present(let at, _), .away(let at): at
        case .unknown: nil
        }
    }
}

struct DeskPresenceInference {
    private static let presenceWindow: TimeInterval = 60
    private var latest: DeskPresence = .unknown
    private var inputInvalidatedThrough: Date?

    mutating func record(_ evidence: DeskPresence) {
        guard let at = evidence.timestamp, latest.timestamp.map({ at >= $0 }) ?? true else { return }
        if case .present(_, .localInput) = evidence {
            if let inputInvalidatedThrough, at <= inputInvalidatedThrough { return }
            if case .present(_, .explicitAction) = latest, latest.timestamp == at { return }
        }
        latest = evidence
    }

    mutating func invalidateInput(through at: Date) {
        inputInvalidatedThrough = max(inputInvalidatedThrough ?? at, at)
        if case .present(_, .localInput) = latest { latest = .unknown }
    }

    func inference(at date: Date) -> DeskPresence {
        guard let at = latest.timestamp, date >= at else { return .unknown }
        if case .present = latest, date.timeIntervalSince(at) >= Self.presenceWindow { return .unknown }
        return latest
    }
}
