import StandLockCore
import SwiftUI

enum StatisticsChartMark {
    static func draw(
        _ segment: StatisticsTimeline.Segment, in context: GraphicsContext, track: CGRect,
        axis: StatisticsClockAxis, transition: StatisticsTimeline.ClockTransition?, vertical: Bool
    ) {
        let start = axis.position(segment.time.startSecond)
        let end = axis.position(segment.time.endSecond)
        guard end > start else { return }
        let repeated = transition.map {
            $0.kind == .repeated && segment.time.startSecond >= $0.startSecond && segment.time.endSecond <= $0.endSecond
        } ?? false
        let breadth: CGFloat = repeated ? 0.30 : 0.52
        let inset: CGFloat = repeated ? (segment.time.isRepeated ? 0.54 : 0.16) : 0.24
        let rect: CGRect
        if vertical {
            rect = CGRect(x: track.minX + track.width * inset, y: track.minY + track.height * start,
                          width: track.width * breadth, height: track.height * (end - start))
        } else {
            let height = repeated ? track.height * 0.43 : track.height
            let y = repeated && segment.time.isRepeated ? track.maxY - height : track.minY
            rect = CGRect(x: track.minX + track.width * start, y: y,
                          width: track.width * (end - start), height: height)
        }
        draw(segment.kind, in: context, rect: rect)
    }

    static func drawClockChange(
        _ transition: StatisticsTimeline.ClockTransition, in context: GraphicsContext,
        track: CGRect, axis: StatisticsClockAxis, vertical: Bool
    ) {
        let start = axis.position(transition.startSecond)
        let end = axis.position(transition.endSecond)
        guard end > start else { return }
        let rect = vertical
            ? CGRect(x: track.minX, y: track.height * start, width: track.width, height: track.height * (end - start))
            : CGRect(x: track.width * start, y: track.minY, width: track.width * (end - start), height: track.height)
        let shape = Path(rect)
        if transition.kind == .skipped {
            context.fill(shape, with: .color(.secondary.opacity(0.12)))
            hatch(in: context, rect: rect, shape: shape, color: .secondary.opacity(0.25), spacing: 6)
        } else {
            context.stroke(shape, with: .color(.secondary.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        }
    }

    static func draw(_ kind: StatisticsTimeline.Kind, in context: GraphicsContext, rect: CGRect) {
        let shape = Path(roundedRect: rect, cornerRadius: min(2, min(rect.width, rect.height) / 3))
        switch kind {
        case .work:
            context.fill(shape, with: .color(StatisticsChartColor.work))
        case .observedRest:
            context.fill(shape, with: .color(StatisticsChartColor.rest))
        case .inferredRest:
            context.fill(shape, with: .color(StatisticsChartColor.rest.opacity(0.28)))
            hatch(in: context, rect: rect, shape: shape, color: StatisticsChartColor.rest, spacing: 4)
            context.stroke(shape, with: .color(StatisticsChartColor.rest), lineWidth: 0.65)
        case .pending:
            context.fill(shape, with: .color(.secondary.opacity(0.16)))
            context.stroke(shape, with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
        }
    }

    private static func hatch(in context: GraphicsContext, rect: CGRect, shape: Path, color: Color, spacing: CGFloat) {
        var clipped = context
        clipped.clip(to: shape)
        let lines = Path { path in
            for x in stride(from: rect.minX - rect.height, to: rect.maxX, by: spacing) {
                path.move(to: CGPoint(x: x, y: rect.maxY))
                path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            }
        }
        clipped.stroke(lines, with: .color(color), lineWidth: 1)
    }
}

enum StatisticsChartColor {
    static let work = Color(red: 0.21, green: 0.47, blue: 0.73)
    static let rest = Color(red: 0.08, green: 0.52, blue: 0.41)

    static func label(_ kind: StatisticsTimeline.Kind) -> LocalizedStringKey {
        switch kind {
        case .work: "Work phases"
        case .observedRest: "Observed or confirmed rest"
        case .inferredRest: "Inferred rest"
        case .pending: "Pending confirmation"
        }
    }
}

struct StatisticsTimelineSwatch: View {
    let kind: StatisticsTimeline.Kind

    var body: some View {
        Canvas { context, size in
            StatisticsChartMark.draw(kind, in: context, rect: CGRect(origin: .zero, size: size))
        }
        .frame(width: 15, height: 10)
        .accessibilityHidden(true)
    }
}
