#if STANDLOCK_STATISTICS_PROTOTYPE
import SwiftUI

enum StatisticsPrototypePalette {
    static let paper = rgb(0xf5f7f3)
    static let ink = rgb(0x202923)
    static let muted = rgb(0x5e6c63)
    static let line = rgb(0xe2e8e2)
    static let accent = rgb(0x14644f)
    static let selection = rgb(0xe7f3ee)
    static let track = rgb(0xf0f3f1)
    static let estimate = rgb(0x94a79b)
    static let work = rgb(0x3678ba)
    static let rest = rgb(0x158268)
    static let inferredBackground = rgb(0xd3eae1)
    static let inferredLine = rgb(0x83b9a6)
    static let unknown = rgb(0xd9dedb)
    static let unknownLine = rgb(0x909b93)
    static let heat = [0xf0f3f0, 0xe0f2e9, 0xb6dfcb, 0x7bc0a2, 0x378c6e, 0x17624d].map(rgb)

    private static func rgb(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }
}

struct StatisticsPrototypeSwatch: View {
    let kind: StatisticsPrototypeSnapshot.Kind

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 3)
        switch kind {
        case .recorded:
            shape.fill(StatisticsPrototypePalette.rest)
        case .work:
            shape.fill(StatisticsPrototypePalette.work)
        case .inferred:
            shape.fill(StatisticsPrototypePalette.inferredBackground)
                .overlay {
                    Canvas { context, size in
                        let lines = Path { path in
                            for x in stride(from: -size.height, to: size.width, by: 5) {
                                path.move(to: CGPoint(x: x, y: size.height))
                                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                            }
                        }
                        context.stroke(lines, with: .color(StatisticsPrototypePalette.inferredLine), lineWidth: 1.5)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(StatisticsPrototypePalette.inferredLine, lineWidth: 0.5))
        case .unknown:
            shape.fill(StatisticsPrototypePalette.unknown)
                .overlay {
                    shape.strokeBorder(StatisticsPrototypePalette.unknownLine, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
        case .excluded:
            shape.strokeBorder(StatisticsPrototypePalette.unknownLine.opacity(0.6), lineWidth: 1)
        }
    }
}
#endif
