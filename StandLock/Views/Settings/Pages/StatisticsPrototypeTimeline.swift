#if STANDLOCK_STATISTICS_PROTOTYPE
import SwiftUI

struct StatisticsPrototypeTimeline: View {
    struct Day: Identifiable {
        let id: String
        let weekday: String
        let date: String
        let number: Int
        let enabled: Bool
        let segments: [StatisticsPrototypeSnapshot.Segment]
    }

    let days: [Day]
    let displayAllDay: Bool
    @Binding var selection: String

    var body: some View {
        let domain = StatisticsPrototypeTimeDomain(segments: days.flatMap(\.segments), fullDay: displayAllDay)
        let hasSegments = days.contains { !$0.segments.isEmpty }
        let height: CGFloat = hasSegments ? 195 : 116
        return HStack(alignment: .top, spacing: 7) {
            VStack(spacing: 5) {
                ZStack {
                    GeometryReader { proxy in
                        Path { path in
                            for tick in domain.ticks {
                                let y = proxy.size.height * domain.fraction(tick)
                                path.move(to: CGPoint(x: 0, y: y))
                                path.addLine(to: CGPoint(x: proxy.size.width, y: y))
                            }
                        }
                        .stroke(StatisticsPrototypePalette.line, lineWidth: 1)
                    }
                    HStack(spacing: 0) {
                        ForEach(days) { day in
                            Button { selection = day.id } label: {
                                GeometryReader { proxy in
                                    let width = proxy.size.width
                                    ZStack(alignment: .topLeading) {
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(selection == day.id ? StatisticsPrototypePalette.selection.opacity(0.6) : .clear)
                                        ForEach(Array(day.segments.enumerated()), id: \.offset) { _, segment in
                                            let start = domain.fraction(segment.start)
                                            let end = domain.fraction(segment.end)
                                            if end > start {
                                                StatisticsPrototypeSwatch(kind: segment.kind)
                                                    .frame(width: width * 0.45, height: max(2, proxy.size.height * (end - start)))
                                                    .offset(x: width * 0.275, y: proxy.size.height * start)
                                            }
                                        }
                                    }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .contentShape(Rectangle())
                                    .overlay(alignment: .trailing) {
                                        Rectangle()
                                            .strokeBorder(StatisticsPrototypePalette.line.opacity(0.6), style: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
                                            .frame(width: 0.5)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(!day.enabled)
                            .accessibilityHidden(true)
                        }
                    }
                    if !hasSegments {
                        Text("这三天没有带起止时间的记录")
                            .font(.caption)
                            .foregroundStyle(StatisticsPrototypePalette.muted)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.white, in: RoundedRectangle(cornerRadius: 6))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6).strokeBorder(StatisticsPrototypePalette.line)
                            }
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: height)
                HStack(spacing: 0) {
                    ForEach(days) { day in
                        Button { selection = day.id } label: {
                            VStack(spacing: 2) {
                                Text(day.weekday)
                                    .font(.caption.weight(.semibold))
                                Text(day.number, format: .number)
                                    .font(.caption2)
                                    .foregroundStyle(StatisticsPrototypePalette.muted)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background {
                                if selection == day.id {
                                    RoundedRectangle(cornerRadius: 5).fill(StatisticsPrototypePalette.selection)
                                }
                            }
                            .contentShape(Rectangle())
                            .opacity(day.enabled ? 1 : 0.42)
                        }
                        .buttonStyle(.plain)
                        .disabled(!day.enabled)
                        .accessibilityLabel(day.date)
                        .accessibilityAddTraits(selection == day.id ? .isSelected : [])
                    }
                }
            }
            GeometryReader { proxy in
                ForEach(domain.ticks, id: \.self) { tick in
                    Text(StatisticsPrototypeTimeDomain.clock(tick))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(StatisticsPrototypePalette.muted)
                        .position(x: proxy.size.width / 2, y: proxy.size.height * domain.fraction(tick))
                }
            }
            .frame(width: 32, height: height)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("七天共用钟点轴")
    }
}

struct StatisticsPrototypeTimeDomain {
    let start: Double
    let end: Double

    init(segments: [StatisticsPrototypeSnapshot.Segment], fullDay: Bool) {
        if fullDay {
            start = 0
            end = 86_400
        } else if let first = segments.map(\.start).min(), let last = segments.map(\.end).max() {
            start = max(0, floor((first - 600) / 7_200) * 7_200)
            end = min(86_400, ceil((last + 600) / 7_200) * 7_200)
        } else {
            start = 8 * 3_600
            end = 22 * 3_600
        }
    }

    var ticks: [Double] {
        let span = end - start
        let step = span <= 14_400 ? 3_600.0 : span <= 36_000 ? 7_200.0 : 10_800.0
        return Array(stride(from: start, to: end, by: step)) + [end]
    }

    func fraction(_ seconds: Double) -> CGFloat {
        CGFloat(min(1, max(0, (seconds - start) / max(1, end - start))))
    }

    static func clock(_ seconds: Double, includeSeconds: Bool = false) -> String {
        let time = Int(seconds.rounded(.down))
        let label = String(format: "%02d:%02d", time / 3_600, time / 60 % 60)
        return includeSeconds ? label + String(format: ":%02d", time % 60) : label
    }
}
#endif
