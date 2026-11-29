import StandLockCore
import SwiftUI

struct StatisticsClockAxis {
    let start: TimeInterval
    let end: TimeInterval

    init(segments: [StatisticsTimeline.Segment], displayAllDay: Bool) {
        if !displayAllDay, let first = segments.map(\.time.startSecond).min(),
           let last = segments.map(\.time.endSecond).max() {
            start = max(0, floor((first - 600) / 7_200) * 7_200)
            end = min(86_400, ceil((last + 600) / 7_200) * 7_200)
        } else {
            start = 0
            end = 86_400
        }
    }

    var ticks: [TimeInterval] {
        let span = end - start
        let step = span <= 14_400 ? 3_600.0 : span <= 36_000 ? 7_200.0 : 10_800.0
        return Array(stride(from: start, to: end - step * 0.5, by: step)) + [end]
    }

    func position(_ seconds: TimeInterval) -> CGFloat {
        CGFloat(min(1, max(0, (seconds - start) / (end - start))))
    }

    static func clock(_ seconds: TimeInterval, includeSeconds: Bool = false) -> String {
        let time = Int(seconds.rounded(.down))
        if includeSeconds {
            return String(format: "%02d:%02d:%02d", time / 3_600, time / 60 % 60, time % 60)
        }
        return String(format: "%02d:%02d", time / 3_600, time / 60 % 60)
    }

    static func range(_ span: StatisticsTimeline.ClockSpan) -> String {
        "\(clock(span.startSecond, includeSeconds: true))–\(clock(span.endSecond, includeSeconds: true)) \(utcOffset(span.utcOffset))"
    }

    static func utcOffset(_ offset: Int) -> String {
        let minutes = abs(offset) / 60
        let sign = offset < 0 ? "−" : "+"
        return "UTC" + sign + String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}

struct StatisticsClockTransitionNote: View {
    let days: [StatisticsTimeline.Day]

    var body: some View {
        if days.contains(where: { $0.clockTransition?.kind == .repeated }) {
            Text("Repeated clock times use two lanes.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        if days.contains(where: { $0.clockTransition?.kind == .skipped }) {
            Text("The shaded clock gap marks a change to daylight saving time.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}
