import Foundation

struct StatisticsTimelineEvidence {
    let kind: StatisticsTimeline.Kind
    let start: Date
    let end: Date

    static func rest(_ interval: RestInterval, from lower: Date, through upper: Date) -> [Self] {
        func segment(_ kind: StatisticsTimeline.Kind, from start: Date, to end: Date) -> Self? {
            let start = max(start, lower)
            let end = min(end, upper)
            return start < end ? Self(kind: kind, start: start, end: end) : nil
        }

        guard interval.correction != .excluded, interval.isReminderOnly != true || interval.correction != nil else {
            return []
        }
        guard let range = interval.recordedRange else {
            guard interval.endEvidence == .interruption,
                  interval.startEvidence != .unknown, interval.startEvidence != .interruption else { return [] }
            return [segment(.pending, from: interval.start, to: interval.end)].compactMap { $0 }
        }

        if case .bounds = interval.correction {
            return [segment(.observedRest, from: range.start, to: range.end)].compactMap { $0 }
        }
        if let from = interval.observedFrom, let until = interval.observedUntil, from < until {
            let observedStart = max(from, range.start)
            let observedEnd = min(until, range.end)
            if observedStart < observedEnd {
                let hasKnownTail = interval.endEvidence != .unknown && interval.endEvidence != .interruption
                let tailEnd = hasKnownTail ? range.end : min(range.end, interval.knownThrough ?? observedEnd)
                return [
                    segment(.inferredRest, from: range.start, to: observedStart),
                    segment(.observedRest, from: observedStart, to: observedEnd),
                    segment(.inferredRest, from: observedEnd, to: tailEnd),
                ].compactMap { $0 }
            }
        }

        let hasObservedLock = (interval.startEvidence == .screenLocked || interval.startEvidence == .pomodoroBoundary)
            && (interval.endEvidence == .screenUnlocked || interval.endEvidence == .pomodoroBoundary)
        let hasObservedBoundary = hasObservedLock || interval.startEvidence == .fullscreen || interval.endEvidence == .fullscreen
        let hasInputBoundary = interval.startEvidence == .inputEstimate || interval.endEvidence == .inputEstimate
        let kind: StatisticsTimeline.Kind = hasObservedBoundary && !hasInputBoundary ? .observedRest : .inferredRest
        return [segment(kind, from: range.start, to: range.end)].compactMap { $0 }
    }

    static func normalized(_ evidence: [Self]) -> [Self] {
        struct Change {
            let at: Date
            let kind: StatisticsTimeline.Kind
            let delta: Int
        }

        let changes = evidence.flatMap { segment in
            [Change(at: segment.start, kind: segment.kind, delta: 1),
             Change(at: segment.end, kind: segment.kind, delta: -1)]
        }.sorted { $0.at < $1.at }

        let priority: [StatisticsTimeline.Kind] = [.observedRest, .inferredRest, .pending, .work]
        var active: [StatisticsTimeline.Kind: Int] = [:]
        var result: [Self] = []
        var index = changes.startIndex
        while index < changes.endIndex {
            let boundary = changes[index].at
            repeat {
                let change = changes[index]
                active[change.kind, default: 0] += change.delta
                index += 1
            } while index < changes.endIndex && changes[index].at == boundary

            guard index < changes.endIndex, let winner = priority.first(where: { active[$0, default: 0] > 0 }) else {
                continue
            }
            let end = changes[index].at
            if let last = result.last, last.kind == winner, last.end == boundary {
                result[result.count - 1] = Self(kind: winner, start: last.start, end: end)
            } else {
                result.append(Self(kind: winner, start: boundary, end: end))
            }
        }
        return result
    }
}
