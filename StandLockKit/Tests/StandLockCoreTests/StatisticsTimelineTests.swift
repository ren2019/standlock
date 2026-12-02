import Foundation
import Testing
@testable import StandLockCore

struct StatisticsTimelineTests {
    private func instant(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    private func calendar(_ zone: String = "UTC") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func inferred(_ start: Date, _ end: Date, id: UUID = UUID()) -> RestInterval {
        RestInterval(id: id, start: start, end: end, startEvidence: .inputEstimate, endEvidence: .inputEstimate)
    }

    @Test(arguments: [false, true])
    func overlappingEvidenceUsesPriorityAndRevealsUnderlyingWorkAfterExclusion(reversed: Bool) {
        var history = BreakHistory()
        let start = instant("2025-06-03T10:00:00Z")
        let now = start + 45 * 60
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let inferred = inferred(start, start + 20 * 60, id: reversed ? second : first)
        let confirmed = self.inferred(start, start + 10 * 60, id: reversed ? first : second)
        let pending = RestInterval(start: start + 15 * 60, end: start + 25 * 60,
                                   startEvidence: .inputEstimate, endEvidence: .interruption)
        for rest in reversed ? [pending, confirmed, inferred] : [inferred, confirmed, pending] {
            history.recordInterval(rest)
        }
        history.correctInterval(id: confirmed.id, with: .bounds(start: start, end: start + 10 * 60), now: now)
        history.recordWorkInterval(WorkInterval(start: start, knownThrough: start + 30 * 60, isOpen: false))
        history.recordWorkInterval(WorkInterval(start: start + 30 * 60, knownThrough: start + 35 * 60, isOpen: false))

        let timeline = StatisticsTimeline(history: history, period: .today, anchor: now, now: now, calendar: calendar())
        let segments = timeline.days[0].segments
        #expect(segments.map(\.kind) == [.observedRest, .inferredRest, .pending, .work])
        #expect(segments.map { $0.time.interval.duration } == [600, 600, 300, 600])
        #expect(timeline.aggregate.recordedBreakTime == 1200)
        #expect(timeline.workDuration == 600)
        #expect(timeline.restCount == 2)
        #expect(timeline.days[0].restDetails.count == 3)

        history.correctInterval(id: inferred.id, with: .excluded, now: now)
        let edited = StatisticsTimeline(history: history, period: .today, anchor: now, now: now, calendar: calendar())
        #expect(edited.days[0].segments.map(\.kind) == [.observedRest, .work, .pending, .work])
        #expect(edited.aggregate.recordedBreakTime == 600)
        #expect(edited.workDuration == 900)
        #expect(edited.days[0].restDetails.first { $0.id == inferred.id }?.creditedDuration == 0)
    }

    @Test func mixedRestAndAnAwaitingReturnUseOnlySupportedBoundaries() {
        var history = BreakHistory()
        let start = instant("2025-06-03T10:00:00Z")
        history.recordInterval(RestInterval(start: start, end: start + 20 * 60,
                                            startEvidence: .inputEstimate, endEvidence: .inputEstimate,
                                            observedFrom: start + 5 * 60, observedUntil: start + 15 * 60))
        let waiting = RestInterval(start: start + 30 * 60, end: start + 45 * 60,
                                   startEvidence: .inputEstimate, endEvidence: .unknown,
                                   outcome: .completed, knownThrough: start + 35 * 60)
        history.recordInterval(waiting)
        let now = start + 60 * 60
        let timeline = StatisticsTimeline(history: history, period: .today, anchor: now, now: now, calendar: calendar())
        let segments = timeline.days[0].segments
        #expect(segments.map(\.kind) == [.inferredRest, .observedRest, .inferredRest, .inferredRest])
        #expect(segments.map { $0.time.interval.duration } == [300, 600, 300, 300])
        #expect(segments.last?.time.interval.end == start + 35 * 60)
        #expect(timeline.days[0].restDetails.first { $0.id == waiting.id }?.creditedDuration == 300)
        #expect(timeline.aggregate.recordedBreakTime == 25 * 60)
    }

    @Test func actualLockIsObservedRestOnBothSidesOfMidnight() throws {
        let midnight = instant("2025-06-04T00:00:00Z")
        let lockedAt = midnight - 240
        let unlockedAt = midnight + 240
        var history = BreakHistory()
        history.recordInterval(RestInterval(start: lockedAt - 360, end: lockedAt,
                                            startEvidence: .inputEstimate, endEvidence: .screenLocked))
        history.recordInterval(RestInterval(start: lockedAt, end: unlockedAt,
                                            startEvidence: .screenLocked, endEvidence: .screenUnlocked))
        let timeline = StatisticsTimeline(history: history, period: .week, anchor: unlockedAt,
                                          now: unlockedAt, calendar: calendar())
        let firstDay = try #require(timeline.days.first { $0.date == midnight - 86400 })
        let secondDay = try #require(timeline.days.first { $0.date == midnight })
        #expect(firstDay.segments.map(\.kind) == [.inferredRest, .observedRest])
        #expect(firstDay.recordedRestDuration == 600)
        #expect(secondDay.segments.map(\.kind) == [.observedRest])
        #expect(secondDay.recordedRestDuration == 240)
        #expect(timeline.aggregate.recordedBreakTime == 840)
    }

    @Test func lockSegmentsClippedToPomodoroSessionsRemainObservedRest() {
        let start = instant("2025-06-03T10:00:00Z")
        var history = BreakHistory()
        history.recordInterval(RestInterval(start: start, end: start + 60,
                                            startEvidence: .screenLocked, endEvidence: .pomodoroBoundary))
        history.recordInterval(RestInterval(start: start + 120, end: start + 180,
                                            startEvidence: .pomodoroBoundary, endEvidence: .pomodoroBoundary))
        history.recordInterval(RestInterval(start: start + 240, end: start + 300,
                                            startEvidence: .pomodoroBoundary, endEvidence: .screenUnlocked))
        let now = start + 600
        let timeline = StatisticsTimeline(history: history, period: .today, anchor: now, now: now, calendar: calendar())
        #expect(timeline.days[0].segments.map(\.kind) == [.observedRest, .observedRest, .observedRest])
        #expect(timeline.aggregate.recordedBreakTime == 180)
    }

    @Test(arguments: [StatsPeriod.today, .week, .month])
    func correctionsChangeIntervalCreditButRetainFullEditableBoundsAndLegacyEstimate(period: StatsPeriod) throws {
        var history = BreakHistory()
        let start = instant("2025-06-03T18:00:00Z")
        let now = start + 60 * 60
        let rest = inferred(start, start + 60)
        history.enableIntervalTiming(at: start, legacyStatistics: nil, hasActiveSchedule: true, averageBreakDuration: 300)
        history.upsert(DailyBreakRecord(dateKey: "2025-06-03", breaksCompleted: 2, totalBreakDuration: 600))
        history.recordInterval(rest)
        history.correctInterval(id: rest.id, with: .bounds(start: start - 600, end: start + 600), now: now)
        let edited = StatisticsTimeline(history: history, period: period, anchor: now, now: now, calendar: calendar())
        let day = try #require(edited.days.first { $0.record?.dateKey == "2025-06-03" })
        let detail = try #require(day.restDetails.first)
        #expect(detail.interval.displayedBounds.start == start - 600)
        #expect(detail.interval.displayedBounds.end == start + 600)
        #expect(detail.creditedDuration == 600)
        #expect(day.segments.first?.time.interval.start == start)
        #expect(edited.aggregate.recordedBreakTime == 600)
        #expect(edited.aggregate.totalCompleted == 2)
        #expect(edited.aggregate.legacyEstimatedBreakTime == 600)
        #expect(day.monthStatus == .recorded(.under15))

        history.correctInterval(id: rest.id, with: .bounds(start: start - 1200, end: start - 600), now: now)
        let earlier = StatisticsTimeline(history: history, period: period, anchor: now, now: now, calendar: calendar())
        let earlierDay = try #require(earlier.days.first { $0.date == day.date })
        #expect(earlierDay.monthStatus == .zero)
        #expect(earlierDay.restDetails.first?.creditedDuration == 0)
        #expect(earlierDay.segments.isEmpty)
        #expect(earlier.aggregate.recordedBreakTime == 0)
        #expect(earlier.aggregate.legacyEstimatedBreakTime == 600)
    }

    @Test func historicalPeriodSelectionKeepsOverviewAndDayNavigationCrossesEmptyDates() throws {
        var history = BreakHistory()
        let now = instant("2025-06-30T14:00:00Z")
        let tuesday = instant("2025-06-03T00:00:00Z")
        let friday = instant("2025-06-06T00:00:00Z")
        history.recordInterval(inferred(tuesday + 9 * 3600, tuesday + 9 * 3600 + 300))
        history.recordInterval(inferred(friday + 9 * 3600, friday + 9 * 3600 + 1800))
        history.upsert(DailyBreakRecord(dateKey: "2025-06-03", breaksCompleted: 1))
        history.upsert(DailyBreakRecord(dateKey: "2025-06-06", breaksCompleted: 1))
        let week = StatisticsTimeline(history: history, period: .week, anchor: tuesday, now: now, calendar: calendar())
        #expect(week.days.count == 7)
        #expect(week.range == DateInterval(start: tuesday - 86_400, end: tuesday + 6 * 86_400))
        #expect(week.selection() == friday)
        #expect(week.selection(retaining: tuesday) == tuesday)
        #expect(week.aggregate.recordedBreakTime == 2100)
        #expect(week.aggregate.totalCompleted == 2)
        #expect(week.restCount == 2)

        let month = StatisticsTimeline(history: history, period: .month, anchor: tuesday, now: now, calendar: calendar())
        #expect(month.selection(retaining: tuesday) == tuesday)
        #expect(month.aggregate.recordedBreakTime == 2100)
        #expect(month.restCount == 2)

        let currentWeek = StatisticsTimeline(history: history, period: .week, anchor: now, now: now, calendar: calendar())
        #expect(currentWeek.selection() == instant("2025-06-30T00:00:00Z"))
        #expect(currentWeek.range.end == now)
        #expect(currentWeek.adjacentAnchor(by: 1) == nil)

        let adjacentWeek = try #require(currentWeek.adjacentAnchor(by: -1))
        let emptyWeek = StatisticsTimeline(history: history, period: .week, anchor: adjacentWeek, now: now, calendar: calendar())
        #expect(emptyWeek.selection(retaining: tuesday) == instant("2025-06-23T00:00:00Z"))
        let wednesday = instant("2025-06-25T00:00:00Z")
        #expect(emptyWeek.selection(retaining: wednesday) == wednesday)

        let fridayDetail = StatisticsTimeline(history: history, period: .today, anchor: friday, now: now, calendar: calendar())
        let thursday = try #require(fridayDetail.adjacentAnchor(by: -1))
        let emptyDay = StatisticsTimeline(history: history, period: .today, anchor: thursday, now: now, calendar: calendar())
        #expect(emptyDay.days[0].monthStatus == .noData)
        #expect(emptyDay.adjacentAnchor(by: -1) == instant("2025-06-04T00:00:00Z"))

        let mayDay = instant("2025-05-31T00:00:00Z")
        let firstInMonth = StatisticsTimeline(history: history, period: .today, anchor: mayDay, now: now, calendar: calendar())
        #expect(firstInMonth.adjacentAnchor(by: 1) == instant("2025-06-01T00:00:00Z"))
    }

    @Test func currentPeriodPrefersAnOpenWorkDayOverEarlierRestAndClipsAtViewTime() {
        var history = BreakHistory()
        let now = instant("2025-06-06T14:00:00Z")
        let friday = instant("2025-06-06T00:00:00Z")
        let thursday = friday - 86_400
        history.recordInterval(inferred(thursday + 9 * 3600, thursday + 9 * 3600 + 300))
        let initial = StatisticsTimeline(history: history, period: .week, anchor: now, now: now, calendar: calendar())
        #expect(initial.selection() == thursday)

        let neverCheckpointed = WorkInterval(start: now - 600, knownThrough: now - 600, isOpen: false)
        history.recordWorkInterval(neverCheckpointed)
        let recovered = StatisticsTimeline(history: history, period: .week, anchor: now, now: now, calendar: calendar())
        #expect(recovered.selection() == thursday)
        #expect(recovered.days[4].monthStatus == .noData)

        history.recordWorkInterval(WorkInterval(start: now, knownThrough: now, isOpen: true))
        let justOpened = StatisticsTimeline(history: history, period: .week, anchor: now, now: now, calendar: calendar())
        #expect(justOpened.selection() == friday)
        #expect(justOpened.days[4].monthStatus == .zero)
        #expect(justOpened.days[4].segments.isEmpty)

        history.recordWorkInterval(WorkInterval(start: now - 600, knownThrough: now + 600, isOpen: false))
        history.recordInputObservationGap(InputObservationGap(start: now - 480, end: now - 60))
        history.recordInterval(inferred(now + 60, now + 600))
        let during = StatisticsTimeline(history: history, period: .week, anchor: now, now: now, calendar: calendar())
        #expect(during.selection() == friday)
        #expect(during.workDuration == 600)
        #expect(during.aggregate.recordedBreakTime == 300)
        #expect(during.days[4].segments.map(\.kind) == [.work])
        #expect(during.days[4].inputObservationGaps == [DateInterval(start: now - 480, end: now - 60)])
        #expect(during.days[4].monthStatus == .zero)
    }

    @Test(arguments: [false, true])
    func pomodoroOutcomesDoNotDisplaceTheLatestOrdinaryDay(deferred: Bool) {
        var history = BreakHistory()
        let wednesday = instant("2025-06-04T00:00:00Z")
        let thursday = instant("2025-06-05T00:00:00Z")
        let now = thursday + 12 * 3600
        history.recordInterval(inferred(wednesday + 9 * 3600, wednesday + 9 * 3600 + 300))
        let tallies = PomodoroTallies(focusSeconds: 1500, rounds: 1)
        var record = DailyBreakRecord(dateKey: "2025-06-05", breaksCompleted: deferred ? 0 : 1,
                                      hadActiveSchedule: true, pomodoroTallies: tallies)
        record.breaksDeferred = deferred ? 1 : nil
        record.pomodoroBreakSeconds = deferred ? nil : 300
        history.upsert(record)

        let timeline = StatisticsTimeline(history: history, period: .week, anchor: now, now: now, calendar: calendar())
        #expect(timeline.selection() == wednesday)
        #expect(timeline.selection(retaining: thursday) == thursday)
        #expect(!timeline.days[3].hasOrdinarySummary)
        #expect(timeline.aggregate.totalCompleted == (deferred ? 0 : 1))
        #expect(timeline.aggregate.pomodoro == tallies)
        #expect(timeline.aggregate.pomodoroEstimatedBreakTime == (deferred ? 0 : 300))

        record.totalBreakDuration = 600
        history.upsert(record)
        let withEstimate = StatisticsTimeline(history: history, period: .week, anchor: now, now: now, calendar: calendar())
        #expect(withEstimate.selection() == thursday)
        #expect(withEstimate.days[3].hasOrdinarySummary)

        record.totalBreakDuration = 0
        history.upsert(record)
        history.recordWorkInterval(WorkInterval(start: now - 600, knownThrough: now - 60, isOpen: false))
        let withWork = StatisticsTimeline(history: history, period: .week, anchor: now, now: now, calendar: calendar())
        #expect(withWork.selection() == thursday)
        #expect(!withWork.days[3].hasOrdinarySummary)
    }

    @Test func midnightSeparatesDatesAndTheSavedDayKeyStaysPutAfterTimeZoneChange() throws {
        var history = BreakHistory()
        let start = instant("2025-06-01T00:10:00+09:00")
        let end = instant("2025-06-01T00:30:00+09:00")
        let now = instant("2025-06-02T14:00:00-07:00")
        history.recordInterval(inferred(start, end))
        history.upsert(DailyBreakRecord(dateKey: "2025-06-01", breaksCompleted: 1))
        let la = calendar("America/Los_Angeles")
        let may = StatisticsTimeline(history: history, period: .month, anchor: start, now: now, calendar: la)
        let june = StatisticsTimeline(history: history, period: .month, anchor: now, now: now, calendar: la)
        #expect(may.days.last?.monthStatus == .recorded(.under30))
        #expect(may.aggregate.recordedBreakTime == 1200)
        #expect(may.aggregate.totalCompleted == 0)
        #expect(june.days.first?.monthStatus == .noData)
        #expect(june.aggregate.totalCompleted == 1)
        #expect(june.aggregate.recordedBreakTime == 0)

        let tokyo = calendar("Asia/Tokyo")
        let midnight = instant("2025-06-01T00:00:00+09:00")
        history.recordInterval(inferred(midnight - 600, midnight + 300))
        history.recordWorkInterval(WorkInterval(start: midnight - 900, knownThrough: midnight + 300, isOpen: false))
        let mayTokyo = StatisticsTimeline(history: history, period: .month, anchor: midnight - 1, now: now, calendar: tokyo)
        let juneTokyo = StatisticsTimeline(history: history, period: .month, anchor: midnight, now: now, calendar: tokyo)
        let mayLastDay = try #require(mayTokyo.days.last)
        let juneFirstDay = try #require(juneTokyo.days.first)
        let first = try #require(mayLastDay.segments.last?.time)
        let second = try #require(juneFirstDay.segments.first?.time)
        #expect(first.interval.duration == 600)
        #expect(first.endSecond == 86_400)
        #expect(second.interval.duration == 300)
        #expect(second.startSecond == 0)
        #expect(mayTokyo.aggregate.recordedBreakTime == 600)
        #expect(mayLastDay.workDuration == 300)
        #expect(juneTokyo.aggregate.recordedBreakTime == 1500)
        #expect(juneFirstDay.workDuration == 0)
    }

    @Test func dayAndWeekUseElapsedTimeAndDistinctWallClocksAcrossDaylightSaving() throws {
        let cal = calendar("America/New_York")
        let now = instant("2025-11-10T12:00:00-05:00")
        let fallStart = instant("2025-11-02T01:50:00-04:00")
        let fallEnd = instant("2025-11-02T01:10:00-05:00")
        let springStart = instant("2025-03-09T01:50:00-05:00")
        let springEnd = instant("2025-03-09T03:10:00-04:00")
        var history = BreakHistory()
        history.recordInterval(inferred(fallStart, fallEnd))
        history.recordInterval(inferred(springStart, springEnd))

        for period in [StatsPeriod.today, .week] {
            let fall = StatisticsTimeline(history: history, period: period, anchor: fallStart, now: now, calendar: cal)
            let fallDay = try #require(fall.days.last)
            #expect(fall.aggregate.recordedBreakTime == 1200)
            #expect(fallDay.clockTransition?.kind == .repeated)
            #expect(fallDay.clockTransition?.startSecond == 3600)
            #expect(fallDay.clockTransition?.endSecond == 7200)
            #expect(fallDay.segments.map(\.time.startSecond) == [6600, 3600])
            #expect(fallDay.segments.map(\.time.endSecond) == [7200, 4200])
            #expect(fallDay.segments.map(\.time.utcOffset) == [-14_400, -18_000])
            #expect(fallDay.segments.map(\.time.isRepeated) == [false, true])
            #expect(fallDay.restDetails.first?.segments == fallDay.segments)

            let spring = StatisticsTimeline(history: history, period: period, anchor: springStart, now: now, calendar: cal)
            let springDay = try #require(spring.days.last)
            #expect(spring.aggregate.recordedBreakTime == 1200)
            #expect(springDay.clockTransition?.kind == .skipped)
            #expect(springDay.clockTransition?.startSecond == 7200)
            #expect(springDay.clockTransition?.endSecond == 10_800)
            #expect(springDay.segments.map(\.time.startSecond) == [6600, 10_800])
            #expect(springDay.segments.map(\.time.endSecond) == [7200, 11_400])
            #expect(springDay.segments.map(\.time.utcOffset) == [-18_000, -14_400])
        }
    }

    @Test(arguments: [
        (1, StatisticsTimeline.RestBand.under15), (899, .under15), (900, .under30), (1799, .under30),
        (1800, .under60), (3599, .under60), (3600, .under120), (7199, .under120), (7200, .atLeast120),
    ])
    func monthBandsAreFixedAcrossMonths(seconds: Int, band: StatisticsTimeline.RestBand) {
        let now = instant("2025-07-25T10:00:00Z")
        let juneStart = instant("2025-06-03T09:00:00Z")
        let julyStart = instant("2025-07-03T09:00:00Z")
        var history = BreakHistory()
        history.recordInterval(inferred(juneStart, juneStart + Double(seconds)))
        history.recordInterval(inferred(julyStart, julyStart + Double(seconds)))
        for month in [juneStart, julyStart] {
            let timeline = StatisticsTimeline(history: history, period: .month, anchor: month, now: now, calendar: calendar())
            #expect(timeline.days[2].monthStatus == .recorded(band))
        }
    }

    @Test func monthCellsDistinguishLegacyAbsenceAndExcludedEvidence() {
        let now = instant("2025-06-06T10:00:00Z")
        let start = instant("2025-06-03T09:00:00Z")
        let excluded = inferred(start, start + 600)
        var history = BreakHistory()
        history.recordInterval(excluded)
        history.correctInterval(id: excluded.id, with: .excluded, now: now)
        history.upsert(DailyBreakRecord(dateKey: "2025-06-03", breaksCompleted: 1, totalBreakDuration: 300))
        history.upsert(DailyBreakRecord(dateKey: "2025-06-04", breaksCompleted: 1, totalBreakDuration: 300))
        history.upsert(DailyBreakRecord(dateKey: "2025-06-05", hadActiveSchedule: false,
                                       pomodoroTallies: PomodoroTallies(focusSeconds: 1200, rounds: 1)))
        let timeline = StatisticsTimeline(history: history, period: .month, anchor: now, now: now, calendar: calendar())
        #expect(timeline.days[2].monthStatus == .zero)
        #expect(timeline.days[2].restDetails.count == 1)
        #expect(timeline.days[2].segments.isEmpty)
        #expect(timeline.days[3].monthStatus == .estimated)
        #expect(timeline.days[4].monthStatus == .noData)
        #expect(timeline.days[5].monthStatus == .noData)
        #expect(timeline.selection() == instant("2025-06-04T00:00:00Z"))
        #expect(timeline.aggregate.pomodoro.focusSeconds == 1200)
    }
}
