#if STANDLOCK_STATISTICS_PROTOTYPE
import SwiftUI

/// A read-only design preview using illustrative data.
struct StatisticsPrototypeView: View {
    private enum Period: String, CaseIterable {
        case day = "日"
        case week = "周"
        case month = "月"

        var title: String {
            switch self {
            case .day: "当日时间线"
            case .week: "每周时间线"
            case .month: "每月休息热力图"
            }
        }
    }

    private static let snapshot = StatisticsPrototypeSnapshot.read()
    private static let weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
    private static let heatLabels = ["无记录", "<15 分", "15–29 分", "30–59 分", "60–119 分", "≥120 分"]
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3_600)!
        return calendar
    }()

    @State private var period: Period = .week
    @State private var selected = Self.snapshot?.lastDate ?? ""
    @State private var displayAllDay = false

    var body: some View {
        SettingsPageLayout(title: Text("工作与休息").font(.system(size: 20, weight: .bold)), accessory: {
            Picker("统计周期", selection: $period) {
                ForEach(Period.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
        }) {
            if let snapshot = Self.snapshot {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        overview(snapshot).frame(minWidth: 455, maxWidth: .infinity)
                        details(snapshot).frame(width: 278)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        overview(snapshot)
                        details(snapshot)
                    }
                }
                .frame(maxWidth: 1_128, alignment: .leading)
                Text("示例数据 · \(rangeLabel(snapshot)) · 本地时间。逐段记录自 \(snapshot.started) 开始。")
                    .font(.caption)
                    .foregroundStyle(StatisticsPrototypePalette.muted)
            } else {
                Text("预览数据无法读取。").foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(StatisticsPrototypePalette.ink)
        .background(StatisticsPrototypePalette.paper)
    }

    private func overview(_ snapshot: StatisticsPrototypeSnapshot) -> some View {
        let keys = period == .day ? [selected] : snapshot.days.keys.sorted()
        let logged = keys.compactMap { snapshot.days[$0] }
        let legacy = logged.reduce(0) { $0 + $1.legacy }
        let recorded = logged.reduce(0) { $0 + $1.recorded }
        let work = logged.flatMap(\.segments).filter { $0.kind == .work }.reduce(0.0) { $0 + $1.end - $1.start }
        let hasSegments = logged.contains { !$0.segments.isEmpty }

        return card {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(period.title).font(.headline)
                    Text(period == .day ? dateLabel(selected) : rangeLabel(snapshot))
                        .font(.caption)
                        .foregroundStyle(StatisticsPrototypePalette.muted)
                }
                Spacer()
                HStack(spacing: 4) {
                    Button { stepDay(-1, within: snapshot) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("上一时段")
                        .disabled(period != .day || selected == snapshot.firstDate)
                    Button("最近一天") { selected = snapshot.lastDate }
                    Button { stepDay(1, within: snapshot) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("下一时段")
                        .disabled(period != .day || selected == snapshot.lastDate)
                }
                .controlSize(.small)
            }

            Divider()
            HStack(spacing: 10) {
                metric("已记录休息", recorded > 0 ? duration(recorded) : "—",
                       note: period == .month ? "热力图颜色口径" : "含符合条件的推定休息", emphasize: true)
                Divider().frame(height: 40)
                metric("工作阶段", work > 0 ? duration(work) : "—", note: work > 0 ? "工作计时区间" : "设备未保存历史区间")
                Divider().frame(height: 40)
                metric("历史估算", legacy > 0 ? duration(legacy) : "—", note: "来自旧版日汇总")
            }
            Divider()

            switch period {
            case .week:
                chartCaption(hasSegments: hasSegments)
                let days = weekDates(snapshot).enumerated().map { index, key in
                    StatisticsPrototypeTimeline.Day(
                        id: key, weekday: Self.weekdays[index], date: dateLabel(key), number: dayNumber(key),
                        enabled: snapshot.days[key] != nil, segments: snapshot.days[key]?.segments ?? []
                    )
                }
                StatisticsPrototypeTimeline(days: days, displayAllDay: displayAllDay, selection: $selected)
                Divider()
                historySummary(keys, snapshot: snapshot)
                Divider()
                timelineLegend
            case .day:
                chartCaption(hasSegments: hasSegments)
                dayTimeline(snapshot.days[selected]?.segments ?? [])
                Divider()
                timelineLegend
            case .month:
                monthGrid(snapshot)
                Divider()
                HStack(spacing: 10) {
                    ForEach(Array(Self.heatLabels.enumerated()), id: \.offset) { index, label in
                        legendItem(label) {
                            RoundedRectangle(cornerRadius: 2).fill(StatisticsPrototypePalette.heat[index])
                        }
                    }
                }
            }
        }
    }

    private func chartCaption(hasSegments: Bool) -> some View {
        HStack {
            Text("设备本地时间")
                .font(.caption2)
                .foregroundStyle(StatisticsPrototypePalette.muted)
            Spacer()
            if hasSegments {
                Button(displayAllDay ? "聚焦记录时段" : "显示全天") { displayAllDay.toggle() }
                    .controlSize(.small)
            }
        }
    }

    private func historySummary(_ keys: [String], snapshot: StatisticsPrototypeSnapshot) -> some View {
        let maximum = max(1, keys.compactMap { snapshot.days[$0]?.legacy }.max() ?? 0)
        return VStack(alignment: .leading, spacing: 8) {
            Text("历史估算休息时长").font(.caption.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                ForEach(keys, id: \.self) { key in
                    if let day = snapshot.days[key] {
                        GridRow {
                            Text("\(dateLabel(key)) · \(day.estimatedMinutes) 分")
                                .monospacedDigit()
                            GeometryReader { proxy in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(StatisticsPrototypePalette.track)
                                    Capsule()
                                        .fill(StatisticsPrototypePalette.estimate)
                                        .frame(width: proxy.size.width * day.legacy / maximum)
                                }
                            }
                            .frame(minWidth: 12, maxWidth: .infinity)
                            .frame(height: 6)
                            .accessibilityHidden(true)
                            Text("完成 \(day.completed) 次 · 跳过 \(day.skipped) 次")
                                .monospacedDigit()
                                .gridColumnAlignment(.trailing)
                        }
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(StatisticsPrototypePalette.muted)
        }
    }

    private var timelineLegend: some View {
        HStack(spacing: 10) {
            ForEach(StatisticsPrototypeSnapshot.Kind.allCases, id: \.self) { kind in
                legendItem(kind.title) { StatisticsPrototypeSwatch(kind: kind) }
            }
        }
    }

    private func legendItem<Swatch: View>(_ title: String, @ViewBuilder swatch: () -> Swatch) -> some View {
        HStack(spacing: 4) {
            swatch().frame(width: 9, height: 9).accessibilityHidden(true)
            Text(title).font(.system(size: 10)).foregroundStyle(StatisticsPrototypePalette.muted)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func monthGrid(_ snapshot: StatisticsPrototypeSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(snapshot.firstDate.prefix(4)) 年 \(monthNumber(snapshot.firstDate)) 月")
                .font(.caption.weight(.semibold))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 4) {
                ForEach(Self.weekdays, id: \.self) { weekday in
                    Text(weekday).font(.caption2).foregroundStyle(StatisticsPrototypePalette.muted)
                }
                ForEach(Array(monthDates(snapshot).enumerated()), id: \.offset) { _, key in
                    if let key {
                        monthCell(key, snapshot: snapshot)
                    } else {
                        Color.clear.frame(height: 33).accessibilityHidden(true)
                    }
                }
            }
        }
    }

    private func monthCell(_ key: String, snapshot: StatisticsPrototypeSnapshot) -> some View {
        let day = snapshot.days[key]
        let seconds = day?.recorded ?? 0
        let heat = seconds <= 0 ? 0 : 1 + [900.0, 1_800, 3_600, 7_200].filter { seconds >= $0 }.count
        let shape = RoundedRectangle(cornerRadius: 5)
        return Button { selected = key } label: {
            VStack(spacing: 2) {
                Text(dayNumber(key), format: .number).font(.caption.weight(selected == key ? .semibold : .regular))
                Text(seconds > 0 ? "\(Int(seconds / 60)) 分" : day == nil ? " " : "估算")
                    .font(.system(size: 9))
            }
            .foregroundStyle(heat >= 4 ? Color.white : StatisticsPrototypePalette.ink)
            .frame(maxWidth: .infinity)
            .frame(height: 33)
            .background(StatisticsPrototypePalette.heat[heat], in: shape)
            .overlay {
                if selected == key {
                    shape.strokeBorder(StatisticsPrototypePalette.accent, lineWidth: 1.5)
                } else if day != nil && heat == 0 {
                    shape.strokeBorder(StatisticsPrototypePalette.estimate, lineWidth: 0.7)
                }
            }
            .contentShape(Rectangle())
            .opacity(day == nil ? 0.46 : 1)
        }
        .buttonStyle(.plain)
        .disabled(day == nil)
        .accessibilityLabel(dateLabel(key))
        .accessibilityAddTraits(selected == key ? .isSelected : [])
    }

    private func details(_ snapshot: StatisticsPrototypeSnapshot) -> some View {
        let day = snapshot.days[selected]
        let intervals = day?.intervals.filter { $0.status != .work } ?? []
        return card {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(dateLabel(selected))明细").font(.headline)
                if let date = date(selected) {
                    let index = (Self.calendar.component(.weekday, from: date) + 5) % 7
                    Text(Self.weekdays[index]).font(.caption).foregroundStyle(StatisticsPrototypePalette.muted)
                }
            }
            HStack(spacing: 6) {
                metric("已记录休息", (day?.recorded ?? 0) > 0 ? duration(day?.recorded ?? 0) : "无记录", emphasize: true)
                    .padding(8)
                    .background(StatisticsPrototypePalette.paper, in: RoundedRectangle(cornerRadius: 7))
                metric("历史估算", day.map { "\($0.estimatedMinutes) 分" } ?? "—")
                    .padding(8)
                    .background(StatisticsPrototypePalette.paper, in: RoundedRectangle(cornerRadius: 7))
            }
            if let day {
                Text("完成 \(day.completed) 次 · 跳过 \(day.skipped) 次")
                    .font(.caption)
                    .foregroundStyle(StatisticsPrototypePalette.muted)
            }
            if period != .day {
                Text("当日时间线").font(.caption.weight(.semibold))
                dayTimeline(day?.segments ?? [])
            }
            Text("休息区间 · \(intervals.count) 条").font(.caption.weight(.semibold))
            ForEach(Array(intervals.enumerated()), id: \.offset) { _, entry in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            legendItem(entry.status.title) { StatisticsPrototypeSwatch(kind: entry.status) }
                            Text("\(StatisticsPrototypeTimeDomain.clock(entry.start, includeSeconds: true)) – \(StatisticsPrototypeTimeDomain.clock(entry.end, includeSeconds: true))")
                                .font(.caption2.monospacedDigit())
                        }
                        Spacer()
                        Text(entry.counted > 0 ? duration(entry.counted) : entry.note)
                            .font(.caption.monospacedDigit())
                    }
                    if entry.counted > 0 && (!entry.note.isEmpty || entry.mixed) {
                        Text([entry.note, entry.mixed ? "含键鼠推定边界" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(StatisticsPrototypePalette.muted)
                    }
                }
            }
            if intervals.isEmpty {
                Divider()
                Text("这天保存了日汇总，逐段记录从 \(snapshot.started) 才开始。")
                    .font(.caption)
                    .foregroundStyle(StatisticsPrototypePalette.muted)
            }
        }
    }

    private func dayTimeline(_ segments: [StatisticsPrototypeSnapshot.Segment]) -> some View {
        let domain = StatisticsPrototypeTimeDomain(segments: segments, fullDay: displayAllDay)
        let tracks: [(String, [StatisticsPrototypeSnapshot.Kind])] = [
            ("工作阶段", [.work]), ("休息", [.recorded, .inferred]), ("待确认", [.unknown])
        ]
        return Group {
            if segments.isEmpty {
                Text("当天没有可绘制的起止记录。")
                    .font(.caption)
                    .foregroundStyle(StatisticsPrototypePalette.muted)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 4) {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { _, track in
                        GridRow {
                            Text(track.0).font(.caption2)
                            GeometryReader { proxy in
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 3).fill(StatisticsPrototypePalette.track)
                                    ForEach(Array(segments.filter { track.1.contains($0.kind) }.enumerated()), id: \.offset) { _, segment in
                                        let start = domain.fraction(segment.start)
                                        let end = domain.fraction(segment.end)
                                        if end > start {
                                            StatisticsPrototypeSwatch(kind: segment.kind)
                                                .frame(width: max(2, proxy.size.width * (end - start)))
                                                .offset(x: proxy.size.width * start)
                                        }
                                    }
                                }
                            }
                            .frame(height: 13)
                        }
                    }
                    GridRow {
                        Color.clear.frame(height: 11)
                        HStack {
                            Text(StatisticsPrototypeTimeDomain.clock(domain.start))
                            Spacer()
                            Text(StatisticsPrototypeTimeDomain.clock(domain.end))
                        }
                        .font(.system(size: 9).monospacedDigit())
                    }
                }
                .foregroundStyle(StatisticsPrototypePalette.muted)
            }
        }
    }

    private func metric(_ label: String, _ value: String, note: String? = nil, emphasize: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(StatisticsPrototypePalette.muted)
            Text(value)
                .font(.system(size: 17, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(emphasize ? StatisticsPrototypePalette.accent : StatisticsPrototypePalette.ink)
            if let note {
                Text(note).font(.system(size: 10)).foregroundStyle(StatisticsPrototypePalette.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        return VStack(alignment: .leading, spacing: 9, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(15)
            .background(.white, in: shape)
            .overlay(shape.strokeBorder(StatisticsPrototypePalette.line))
            .accessibilityElement(children: .contain)
    }

    private func weekDates(_ snapshot: StatisticsPrototypeSnapshot) -> [String] {
        guard let first = date(snapshot.firstWeek) else { return [] }
        return (0..<7).compactMap { Self.calendar.date(byAdding: .day, value: $0, to: first).map(key) }
    }

    private func monthDates(_ snapshot: StatisticsPrototypeSnapshot) -> [String?] {
        guard let start = date(String(snapshot.firstDate.prefix(7)) + "-01"),
              let count = Self.calendar.range(of: .day, in: .month, for: start)?.count else { return [] }
        let leading = (Self.calendar.component(.weekday, from: start) + 5) % 7
        return Array(repeating: nil, count: leading)
            + (0..<count).map { Self.calendar.date(byAdding: .day, value: $0, to: start).map(key) }
    }

    private func stepDay(_ amount: Int, within snapshot: StatisticsPrototypeSnapshot) {
        guard let day = date(selected), let next = Self.calendar.date(byAdding: .day, value: amount, to: day) else { return }
        let candidate = key(next)
        if snapshot.days[candidate] != nil { selected = candidate }
    }

    private func date(_ key: String) -> Date? {
        let fields = key.split(separator: "-").compactMap { Int($0) }
        guard fields.count == 3 else { return nil }
        return Self.calendar.date(from: DateComponents(year: fields[0], month: fields[1], day: fields[2]))
    }

    private func key(_ date: Date) -> String {
        let fields = Self.calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", fields.year ?? 0, fields.month ?? 0, fields.day ?? 0)
    }

    private func monthNumber(_ key: String) -> Int { Int(key.dropFirst(5).prefix(2)) ?? 0 }
    private func dayNumber(_ key: String) -> Int { Int(key.suffix(2)) ?? 0 }
    private func dateLabel(_ key: String) -> String { "\(monthNumber(key))月\(dayNumber(key))日" }
    private func rangeLabel(_ snapshot: StatisticsPrototypeSnapshot) -> String {
        "\(dateLabel(snapshot.firstDate)) – \(dateLabel(snapshot.lastDate))"
    }

    private func duration(_ seconds: Double) -> String {
        StatisticsView.restTime(seconds, locale: Locale(identifier: "zh-Hans"))
    }
}
#endif
