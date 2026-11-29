#if STANDLOCK_STATISTICS_PROTOTYPE
import Foundation

struct StatisticsPrototypeSnapshot: Decodable {
    enum Kind: String, Decodable, CaseIterable {
        case work, recorded, inferred, unknown, excluded

        var title: String {
            switch self {
            case .work: "工作阶段"
            case .recorded: "已观察或人工确认"
            case .inferred: "键鼠推定休息"
            case .unknown: "时长待确认"
            case .excluded: "无区间记录"
            }
        }
    }

    struct Segment: Decodable {
        let kind: Kind
        let start: Double
        let end: Double
    }

    struct Interval: Decodable {
        let start: Double
        let end: Double
        let status: Kind
        let counted: Double
        let note: String
        let mixed: Bool
        let segments: [Segment]
    }

    struct Day: Decodable {
        let legacy: TimeInterval
        let recorded: TimeInterval
        let completed: Int
        let skipped: Int
        let intervals: [Interval]

        var segments: [Segment] { intervals.flatMap(\.segments) }

        var estimatedMinutes: Int { Int(legacy / 60) }
    }

    let firstDate: String
    let lastDate: String
    let firstWeek: String
    let started: String
    let days: [String: Day]

    static func read() -> Self? {
        guard let url = Bundle.main.url(forResource: "StatisticsPrototypeSnapshot", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}
#endif
