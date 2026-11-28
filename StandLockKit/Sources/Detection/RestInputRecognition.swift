import Foundation

struct RestInputRecognition {
    static let confirmationWindow: TimeInterval = 0.35

    private struct Candidate {
        var earliest: Date
        var latest: Date
        let expiresAt: Date
        var lastInput: Date
        var confirmed: Bool
    }

    private var pending: Candidate?
    var deadline: Date? { pending?.expiresAt }

    mutating func observe(earliest: Date, latest: Date, isIntentional: Bool) -> [RestInputEvent] {
        if var candidate = pending, latest <= candidate.expiresAt {
            let advancesActivity = earliest > candidate.latest || latest < candidate.earliest
            candidate.confirmed = candidate.confirmed || isIntentional || advancesActivity
            candidate.lastInput = max(candidate.lastInput, latest)
            if earliest < candidate.earliest {
                candidate.earliest = earliest
                candidate.latest = min(latest, candidate.latest)
                pending = candidate
                return [.candidate(at: earliest, expiresAt: candidate.expiresAt)]
            }
            pending = candidate
            return []
        }

        var events = flush(at: latest)
        let expiresAt = latest.addingTimeInterval(Self.confirmationWindow)
        pending = Candidate(earliest: earliest, latest: latest, expiresAt: expiresAt,
                            lastInput: latest, confirmed: isIntentional)
        events.append(.candidate(at: earliest, expiresAt: expiresAt))
        return events
    }

    mutating func flush(at now: Date) -> [RestInputEvent] {
        guard let candidate = pending, now >= candidate.expiresAt else { return [] }
        pending = nil
        guard candidate.confirmed else { return [.rejected(at: candidate.earliest)] }

        let first: RestInputEvent = candidate.earliest == candidate.latest
            ? .returned(at: candidate.earliest)
            : .estimatedReturn(earliest: candidate.earliest, latest: candidate.latest)
        if candidate.lastInput > candidate.latest {
            return [first, .returned(at: candidate.lastInput)]
        }
        return [first]
    }
}
