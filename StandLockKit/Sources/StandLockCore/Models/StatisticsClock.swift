import Foundation

struct StatisticsClock {
    private struct Piece {
        let start: Date
        let end: Date
        let startSecond: TimeInterval
        let offset: Int
        let isRepeated: Bool
    }

    let transition: StatisticsTimeline.ClockTransition?
    private let pieces: [Piece]

    init(day: DateInterval, calendar: Calendar) {
        let zone = calendar.timeZone
        let wall = calendar.dateComponents([.hour, .minute, .second], from: day.start)
        let startSecond = TimeInterval(wall.hour ?? 0) * 3600
            + TimeInterval(wall.minute ?? 0) * 60
            + TimeInterval(wall.second ?? 0)
        let initialOffset = zone.secondsFromGMT(for: day.start)
        let transition = zone.nextDaylightSavingTimeTransition(after: day.start.addingTimeInterval(-1))
        var boundaries = [day.start, day.end]
        var repeated: Range<Date>?
        var clockTransition: StatisticsTimeline.ClockTransition?
        if let transition, transition >= day.start, transition < day.end {
            let before = zone.secondsFromGMT(for: transition.addingTimeInterval(-1))
            let after = zone.secondsFromGMT(for: transition)
            let offsetChange = TimeInterval(after - before)
            let afterClock = startSecond + transition.timeIntervalSince(day.start) + TimeInterval(after - initialOffset)
            if offsetChange != 0 {
                let beforeClock = afterClock - offsetChange
                clockTransition = StatisticsTimeline.ClockTransition(
                    kind: offsetChange > 0 ? .skipped : .repeated,
                    startSecond: max(0, min(beforeClock, afterClock)),
                    endSecond: min(86_400, max(beforeClock, afterClock))
                )
                if transition > day.start { boundaries.append(transition) }
                if offsetChange < 0 {
                    let firstStart = transition.addingTimeInterval(offsetChange)
                    let secondEnd = transition.addingTimeInterval(-offsetChange)
                    if firstStart > day.start { boundaries.append(firstStart) }
                    if secondEnd < day.end { boundaries.append(secondEnd) }
                    repeated = transition..<secondEnd
                }
            }
        }
        self.transition = clockTransition
        boundaries.sort()
        self.pieces = zip(boundaries, boundaries.dropFirst()).map { start, end in
            let offset = zone.secondsFromGMT(for: start)
            let wallAtStart = startSecond + start.timeIntervalSince(day.start) + TimeInterval(offset - initialOffset)
            return Piece(start: start, end: end, startSecond: wallAtStart, offset: offset,
                         isRepeated: repeated?.contains(start) == true)
        }
    }

    func segments(_ evidence: StatisticsTimelineEvidence) -> [StatisticsTimeline.Segment] {
        pieces.compactMap { piece in
            let start = max(piece.start, evidence.start)
            let end = min(piece.end, evidence.end)
            guard start < end else { return nil }
            let startSecond = piece.startSecond + start.timeIntervalSince(piece.start)
            return StatisticsTimeline.Segment(kind: evidence.kind, time: StatisticsTimeline.ClockSpan(
                interval: DateInterval(start: start, end: end),
                startSecond: startSecond,
                endSecond: startSecond + end.timeIntervalSince(start),
                utcOffset: piece.offset,
                isRepeated: piece.isRepeated
            ))
        }
    }
}
