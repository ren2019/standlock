@testable import Coordination
import Foundation
import Scheduling
import StandLockCore
import Testing

@MainActor
struct OrdinaryWorkTimelineTests {
    @Test(arguments: [5, 25])
    func quittingClosesWorkAtTheActualTimeAndPreservesTheNextReminder(minutesBeforeQuit: Int) throws {
        let start = nextDay(at: 9)
        let hardware = MockLocker()
        let original = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: hardware)
        let log = HistoryLog(at: start)
        log.attach(to: original)
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        original.start(with: [schedule], preferences: AppPreferences(), now: start)
        let quitAt = start + Double(minutesBeforeQuit * 60)

        original.finishStatisticsCapture(at: quitAt)
        let snapshot = try roundTrip(original, history: log.history)
        original.stop(now: quitAt)

        let reopened = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: hardware)
        defer { reopened.stop() }
        let reopening = start + 1800
        log.restore(snapshot, at: reopening)
        log.attach(to: reopened)
        reopened.start(with: [schedule], preferences: AppPreferences(), statistics: snapshot.statistics,
                       restoring: snapshot.enforcement, now: reopening)
        let work = reopened.statisticsHistory(log.history, at: reopening + 120).timelineWorkIntervals
            .sorted { $0.start < $1.start }
        try #require(work.count == 2)
        #expect(work[0].start == start)
        #expect(work[0].knownThrough == quitAt)
        #expect(!work[0].isOpen)
        #expect(work[1].start == reopening)
        #expect(work[1].knownThrough == reopening + 120)
        #expect(work[1].isOpen)
        #expect(reopened.localStatus(now: reopening).nextBreakAt == start + 2400)
    }

    @Test(arguments: [false, true])
    func crashRecoveryClosesWorkAtTheSavedCheckpointEvenAfterLiveDisplay(checkpointSaved: Bool) throws {
        let start = nextDay(at: 9)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = HistoryLog(at: start)
        log.attach(to: coordinator)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(), now: start)
        if checkpointSaved {
            coordinator.refreshWorkHistory(at: start + 240)
        }
        let live = try #require(coordinator.statisticsHistory(log.history, at: start + 300).timelineWorkIntervals.first)
        #expect(live.knownThrough == start + 300)
        #expect(live.isOpen)

        let snapshot = try roundTrip(coordinator, history: log.history)
        let reopen = start + 1800
        log.restore(snapshot, at: reopen)
        log.recover(at: reopen, statistics: snapshot.statistics)
        let recovered = try #require(log.history.timelineWorkIntervals.first)
        #expect(log.history.timelineWorkIntervals.count == 1)
        #expect(recovered.id == live.id)
        #expect(recovered.knownThrough == start + (checkpointSaved ? 240 : 0))
        #expect(!recovered.isOpen)
    }

    @Test(arguments: [false, true])
    func workWindowsFollowLocalClockTimeAndMergeAnAdjacentSchedule(joinAtNoon: Bool) throws {
        let start = nextDay(at: 11, minute: 50)
        let noon = nextDay(at: 12)
        let afternoon = nextDay(at: joinAtNoon ? 12 : 13)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = HistoryLog(at: start)
        log.attach(to: coordinator)
        defer { coordinator.stop() }
        let schedules = [
            Schedule(name: "Morning", days: .everyDay, windows: [window(from: 9, to: 12)],
                     breakInterval: 2400, breakDuration: 300),
            Schedule(name: "Afternoon", days: .everyDay, windows: [window(from: joinAtNoon ? 12 : 13, to: 18)],
                     breakInterval: 2400, breakDuration: 300),
        ]
        coordinator.start(with: schedules, preferences: AppPreferences(), now: start)
        #expect(coordinator.localStatus(now: start).nextBreakAt == afternoon + 2400)
        #expect(coordinator.localStatus(now: start).continuousWorkStartedAt == start)
        coordinator.refreshWorkHistory(at: noon + 300)
        if !joinAtNoon {
            #expect(coordinator.localStatus(now: noon + 300).continuousWorkStartedAt == nil)
            let closed = try #require(log.history.timelineWorkIntervals.first)
            #expect(!closed.isOpen)
            #expect(closed.start == start)
            #expect(closed.knownThrough == noon)
        }

        #expect(coordinator.localStatus(now: afternoon).continuousWorkStartedAt == (joinAtNoon ? start : afternoon))
        coordinator.refreshWorkHistory(at: afternoon + 600)
        let work = coordinator.statisticsHistory(log.history, at: afternoon + 600).timelineWorkIntervals
            .sorted { $0.start < $1.start }
        try #require(work.count == (joinAtNoon ? 1 : 2))
        #expect(work.first?.start == start)
        #expect(work.last?.start == (joinAtNoon ? start : afternoon))
        #expect(work.last?.knownThrough == afternoon + 600)
        #expect(coordinator.localStatus(now: afternoon + 600).nextBreakAt == afternoon + 2400)
        #expect(coordinator.localStatus(now: afternoon + 600).continuousWorkStartedAt == (joinAtNoon ? start : afternoon))
    }

    @Test
    func aLateWorkWindowBoundaryStillUsesTheTimeZoneThatSetIt() throws {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        var shanghai = tokyo
        shanghai.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let noon = try #require(tokyo.date(from: DateComponents(year: 2026, month: 7, day: 7, hour: 12)))
        let morning = Schedule(name: "Morning", days: .everyDay, windows: [window(from: 9, to: 12)],
                               breakInterval: 2400, breakDuration: 300)
        var timeline = OrdinaryWorkTimeline()
        let started = timeline.observe(at: noon - 600, coverage: .fixed([morning], tokyo))
        let updated = timeline.observe(at: noon + 5, coverage: .fixed([morning], shanghai))

        let opened = try #require(started.first)
        #expect(updated.count == 2)
        #expect(updated.first == WorkInterval(id: opened.id, start: noon - 600, knownThrough: noon, isOpen: false))
        #expect(updated.last?.start == noon + 5)
        #expect(updated.last?.isOpen == true)
    }

    @Test
    func anEarlySkipKeepsWorkContinuousWithTheLaterRoundAnchor() throws {
        let start = nextDay(at: 9)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = HistoryLog(at: start)
        log.attach(to: coordinator)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(resetIntervalOnSkip: false), now: start)
        coordinator.skipNextBreak(now: start + 600)
        let history = coordinator.statisticsHistory(log.history, at: start + 660)
        let work = try #require(history.timelineWorkIntervals.first)
        #expect(history.timelineWorkIntervals.count == 1)
        #expect(work.start == start)
        #expect(work.knownThrough == start + 660)
        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.localStatus(now: start + 660).nextBreakAt == start + 4800)
    }

    @Test
    func noInputEvidenceCanBeLoggedDuringAContinuingWorkTimerAndRestWhilePaused() throws {
        let start = nextDay(at: 9)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = HistoryLog(at: start)
        log.attach(to: coordinator)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start + 540))
        coordinator.observeRestInput(.unavailable(at: start + 600))
        coordinator.observeRestInput(.available(at: start + 1200))
        coordinator.pause(for: 3600, now: start + 1260)
        let returnAt = start + 1680
        coordinator.observeRestInput(.returned(at: returnAt))

        let history = coordinator.statisticsHistory(log.history, at: returnAt)
        let gap = try #require(history.timelineInputObservationGaps.first)
        let work = try #require(history.timelineWorkIntervals.first)
        let rest = try #require(history.restIntervals(for: .today, referenceDate: returnAt).first)
        #expect(gap.start == start + 600)
        #expect(gap.end == start + 1200)
        #expect(work.start == start)
        #expect(work.knownThrough == start + 1260)
        #expect(!work.isOpen)
        #expect(rest.recordedRange?.duration == 420)
        #expect(rest.scheduleID == nil)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
    }

    @Test(arguments: [false, true])
    func crashRecoveryShowsOnlyTheCheckpointedPortionOfAnInputGap(checkpointSaved: Bool) throws {
        let start = nextDay(at: 9)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = HistoryLog(at: start)
        log.attach(to: coordinator)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(), now: start)
        coordinator.observeRestInput(.available(at: start))
        coordinator.observeRestInput(.unavailable(at: start + 60))
        if checkpointSaved {
            coordinator.refreshWorkHistory(at: start + 240)
        }

        let shownAt = start + 270
        let liveHistory = coordinator.statisticsHistory(log.history, at: shownAt)
        let live = StatisticsTimeline(history: liveHistory, period: .today, anchor: start, now: shownAt,
                                      calendar: .current)
        #expect(live.days.first?.inputObservationGaps == [DateInterval(start: start + 60, end: shownAt)])

        let snapshot = try roundTrip(coordinator, history: log.history)
        let reopened = start + 1800
        log.restore(snapshot, at: reopened)
        let history = StatisticsTimeline(history: log.history, period: .today, anchor: start, now: reopened,
                                         calendar: .current)
        let expected = checkpointSaved ? [DateInterval(start: start + 60, end: start + 240)] : []
        #expect(history.days.first?.inputObservationGaps == expected)
        #expect(history.workDuration == (checkpointSaved ? 240 : 0))
    }

    @Test
    func workAndInputCoverageStopAtSleepAndOnlyResumeWhenFullyAwake() throws {
        let start = nextDay(at: 9)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = HistoryLog(at: start)
        log.attach(to: coordinator)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(), now: start)
        coordinator.observeRestInput(.available(at: start + 210))
        coordinator.observeRestInput(.unavailable(at: start + 240))
        coordinator.handleSystemSleep(now: start + 300)
        coordinator.handleScreenLock(now: start + 301)
        coordinator.handleSystemWake(now: start + 1200)
        coordinator.handleScreenUnlock(now: start + 1500)
        coordinator.observeRestInput(.available(at: start + 1560))

        let history = coordinator.statisticsHistory(log.history, at: start + 1600)
        let work = history.timelineWorkIntervals.sorted { $0.start < $1.start }
        let gaps = history.timelineInputObservationGaps.sorted { $0.start < $1.start }
        try #require(work.count == 2 && gaps.count == 2)
        #expect(work[0].start == start)
        #expect(work[0].knownThrough == start + 300)
        #expect(work[1].start == start + 1500)
        #expect(work[1].knownThrough == start + 1600)
        #expect(gaps[0].start == start + 240)
        #expect(gaps[0].end == start + 300)
        #expect(gaps[1].start == start + 1500)
        #expect(gaps[1].end == start + 1560)
    }

    @Test
    func automaticDeferralAndPomodoroDoNotAccumulateOrdinaryWork() async throws {
        let start = nextDay(at: 9)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = HistoryLog(at: start)
        log.attach(to: coordinator)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(cameraDetection: .deferBreak), now: start)
        let due = start + 2400
        await coordinator.scheduledBreakDue(at: due, context: DetectionContext(cameraActive: true), processingAt: due)
        #expect(coordinator.localStatus(now: due).planState == .deferred)
        coordinator.startPomodoro(.standard, level: .gentle, now: due + 600)
        let session = coordinator.statisticsHistory(log.history, at: due + 900).timelineWorkIntervals
        try #require(session.count == 1)
        #expect(session.first?.knownThrough == due)
        #expect(session.first?.isOpen == false)

        coordinator.stopPomodoro(now: due + 1200)
        let ordinary = coordinator.statisticsHistory(log.history, at: due + 1320).timelineWorkIntervals
            .sorted { $0.start < $1.start }
        #expect(ordinary.count == 2)
        #expect(ordinary.last?.start == due + 1200)
        #expect(ordinary.last?.knownThrough == due + 1320)
    }

    private func nextDay(at hour: Int, minute: Int = 0) -> Date {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date())!
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: tomorrow)!
    }

    private func window(from start: Int, to end: Int) -> TimeWindow {
        TimeWindow(startHour: start, startMinute: 0, endHour: end, endMinute: 0)
    }

    private func roundTrip(_ coordinator: BreakCoordinator, history: BreakHistory) throws -> BreakTrackingSnapshot {
        let statistics = coordinator.currentStatistics
        let snapshot = BreakTrackingSnapshot(history: history, statistics: statistics,
            enforcement: coordinator.captureEnforcementState(), enforcementDay: statistics.date)
        return try JSONDecoder().decode(BreakTrackingSnapshot.self, from: JSONEncoder().encode(snapshot))
    }

    @MainActor
    private final class HistoryLog {
        var history = BreakHistory()

        init(at start: Date) {
            recover(at: start, statistics: nil)
        }

        func attach(to coordinator: BreakCoordinator) {
            coordinator.onWorkInterval = { [weak self] interval, gapCheckpoint in
                self?.history.recordWorkInterval(interval)
                if let gapCheckpoint { self?.history.recordInputObservationGap(gapCheckpoint) }
            }
            coordinator.onInputObservationGap = { [weak self] in self?.history.recordInputObservationGap($0) }
            coordinator.onRestInterval = { [weak self] in self?.history.recordInterval($0) }
        }

        func restore(_ snapshot: BreakTrackingSnapshot, at date: Date) {
            history = snapshot.history
            recover(at: date, statistics: snapshot.statistics)
        }

        func recover(at date: Date, statistics: BreakStatistics?) {
            _ = history.restoreAtLaunch(at: date, savedStatistics: statistics,
                                        hasActiveSchedule: true, averageBreakDuration: 300)
        }
    }
}
