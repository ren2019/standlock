import Foundation
import StandLockCore
import Testing

@Suite("Rest history")
struct RestHistoryTests {
    @Test(arguments: ["2026-06-01", "2026-06-02"])
    func reconcilesRawLegacySnapshotsBeforeAnyRollover(upgradeDay: String) throws {
        let oldDay = date("2026-06-01")
        let cutoff = date(upgradeDay).addingTimeInterval(10 * 3600)
        let oldHistory = #"""
        {"records":{"2026-06-01":{"dateKey":"2026-06-01","breaksCompleted":1,"breaksSkipped":3,\#
        "breaksEscaped":0,"totalBreakDuration":300,"hadActiveSchedule":true}},"bestStreak":1}
        """#
        let oldStatistics = #"""
        {"date":\#(oldDay.timeIntervalSinceReferenceDate),"breaksCompleted":2,"breaksSkipped":1,\#
        "breaksEscaped":1,"breaksDeferred":2,"currentStreak":0,"weeklyEscapeCount":1,"weekStartDate":800000000}
        """#
        var history = try JSONDecoder().decode(BreakHistory.self, from: Data(oldHistory.utf8))
        let stats = try JSONDecoder().decode(BreakStatistics.self, from: Data(oldStatistics.utf8))

        let restored = history.restoreAtLaunch(at: cutoff, savedStatistics: stats,
                                               hasActiveSchedule: true, averageBreakDuration: 300)
        #expect(history.intervalTimingBeganAt == cutoff)

        let migrated = history.aggregateStats(for: .today, referenceDate: oldDay)
        #expect(migrated.totalCompleted == 2)
        #expect(migrated.totalSkipped == 3)
        #expect(migrated.totalEscaped == 1)
        #expect(migrated.legacyEstimatedBreakTime == 600)
        #expect(history.record(for: "2026-06-01")?.breaksDeferred == 2)
        if upgradeDay == "2026-06-02" {
            #expect(restored.totalBreaks == 0)
            #expect(history.aggregateStats(for: .today, referenceDate: cutoff).totalBreakTime == 0)
        } else {
            #expect(restored.breaksCompleted == 2)
            #expect(restored.breaksSkipped == 3)
        }

        history = try JSONDecoder().decode(BreakHistory.self, from: JSONEncoder().encode(history))
        let restoredAgain = history.restoreAtLaunch(at: cutoff.addingTimeInterval(3600), savedStatistics: restored,
                                                    hasActiveSchedule: true, averageBreakDuration: 600)
        #expect(restoredAgain.totalBreaks == restored.totalBreaks)
        #expect(history.intervalTimingBeganAt == cutoff)
        #expect(history.aggregateStats(for: .today, referenceDate: oldDay) == migrated)
    }

    @Test func addsRecordedTimeAndPomodoroEstimateAlongsideFrozenLegacyEstimate() {
        let day = date("2026-06-01", hour: 10)
        var history = BreakHistory()
        history.upsert(DailyBreakRecord(dateKey: "2026-06-01", breaksCompleted: 1, totalBreakDuration: 360))
        history.enableIntervalTiming(at: day, legacyStatistics: nil, hasActiveSchedule: true, averageBreakDuration: 300)
        var stats = BreakStatistics(date: day)
        stats.breaksCompleted = 3
        stats.breaksSkipped = 1
        stats.pomodoroBreakSeconds = 480
        history.recordDay(stats, hasActiveSchedule: true)
        // Two minutes of this interval precede the cutover and were already counted as an estimate.
        history.recordInterval(quiet(start: day.addingTimeInterval(-120), seconds: 540))
        let prematureExit = RestInterval(start: day.addingTimeInterval(600), end: day.addingTimeInterval(840),
                                        startEvidence: .fullscreen, endEvidence: .explicitAction, outcome: .skipped)
        history.recordInterval(prematureExit)

        let result = history.aggregateStats(for: .today, referenceDate: day)
        #expect(result.recordedBreakTime == 420 + 240)
        #expect(result.legacyEstimatedBreakTime == 360)
        #expect(result.pomodoroEstimatedBreakTime == 480)
        #expect(result.totalCompleted == 3)
        #expect(result.totalSkipped == 1)
        #expect(result.completionRate == 0.75)
        #expect(history.restIntervals(for: .today, referenceDate: day).first?.outcome == .skipped)
    }

    @Test func combinesCrossMidnightAndOverlappingCorrectedIntervals() {
        let monday = date("2026-06-01")
        let sunday = monday.addingTimeInterval(-1)
        var history = BreakHistory()
        history.recordInterval(quiet(start: monday.addingTimeInterval(-120), seconds: 420))
        let overlap = quiet(start: monday.addingTimeInterval(420), seconds: 60)
        history.recordInterval(overlap)
        let corrected = history.correctInterval(id: overlap.id,
                                                with: .bounds(start: monday.addingTimeInterval(240), end: monday.addingTimeInterval(480)))
        #expect(corrected)

        for period in [StatsPeriod.today, .week, .month] {
            #expect(history.aggregateStats(for: period, referenceDate: sunday).recordedBreakTime == 120)
            #expect(history.aggregateStats(for: period, referenceDate: monday).recordedBreakTime == 480)
        }
        #expect(history.aggregateStats(for: .year, referenceDate: monday).recordedBreakTime == 600)
        #expect(history.restIntervals(for: .today, referenceDate: sunday).count == 1)
        #expect(history.restIntervals(for: .today, referenceDate: monday).count == 2)
        #expect(history.aggregateStats(for: .today, referenceDate: monday).totalCompleted == 0)
    }

    @Test func rejectsCorrectionsThatEndInTheFuture() {
        let now = Date()
        let interval = quiet(start: now - 600, seconds: 300)
        var history = BreakHistory()
        history.recordInterval(interval)
        let corrected = history.correctInterval(id: interval.id, with: .bounds(start: now - 300, end: now + 60))
        #expect(!corrected)
        #expect(history.restIntervals(for: .today, referenceDate: now - 600).first?.correction == nil)
    }

    @Test func correctionKeepsObservedBoundsAndOutcomeAfterReplayAndRelaunch() throws {
        let start = date("2026-06-01", hour: 10)
        let interval = RestInterval(start: start, end: start.addingTimeInterval(420), startEvidence: .inputEstimate,
                                    endEvidence: .explicitAction, observedFrom: start.addingTimeInterval(120),
                                    observedUntil: start.addingTimeInterval(420), outcome: .completed)
        var history = BreakHistory()
        history.recordInterval(interval)
        var stats = BreakStatistics(date: start)
        stats.breaksCompleted = 1
        history.recordDay(stats, hasActiveSchedule: true)
        let excluded = history.correctInterval(id: interval.id, with: .excluded)
        #expect(excluded)
        history = try JSONDecoder().decode(BreakHistory.self, from: JSONEncoder().encode(history))
        let staleReplay = RestInterval(id: interval.id, start: start, end: start.addingTimeInterval(120),
                                       startEvidence: .inputEstimate, endEvidence: .unknown)
        let repeatedWrite = history.recordInterval(staleReplay)
        #expect(!repeatedWrite)

        let saved = try #require(history.restIntervals(for: .today, referenceDate: start).first)
        #expect(saved.correction == .excluded)
        #expect(saved.observedFrom == start.addingTimeInterval(120))
        #expect(saved.endEvidence == .explicitAction)
        #expect(saved.outcome == .completed)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 0)
        #expect(history.aggregateStats(for: .today, referenceDate: start).totalCompleted == 1)
        let restored = history.correctInterval(id: interval.id, with: nil)
        #expect(restored)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 420)
    }

    @Test func revisingAPreviouslyRecordedLockPreservesManualCorrection() throws {
        let start = Calendar.current.startOfDay(for: Date()) + 3600
        let original = RestInterval(start: start, end: start + 300,
                                    startEvidence: .screenLocked, endEvidence: .screenUnlocked)
        let corrected = RestInterval.Correction.bounds(start: start + 10, end: start + 130)
        var history = BreakHistory()
        let inserted = history.recordInterval(original)
        let appliedCorrection = history.correctInterval(id: original.id, with: corrected, now: start + 300)
        #expect(inserted)
        #expect(appliedCorrection)
        let revised = RestInterval(id: original.id, start: start, end: start + 60,
                                   startEvidence: .screenLocked, endEvidence: .screenUnlocked)

        let updated = history.recordInterval(revised)
        let replayed = history.recordInterval(revised)
        #expect(updated)
        #expect(!replayed)
        let stored = try #require(history.restIntervals(for: .today, referenceDate: start).first)
        #expect(stored.end == start + 60)
        #expect(stored.correction == corrected)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 120)
    }

    @Test func interruptedIdleNeedsConfirmationButKnownFullscreenStillCounts() {
        let start = date("2026-06-01", hour: 10)
        let end = start.addingTimeInterval(400)
        let interrupted = RestInterval(start: start, end: end, startEvidence: .inputEstimate, endEvidence: .interruption)
        let fullscreenStart = start.addingTimeInterval(500)
        let fullscreen = RestInterval(start: fullscreenStart, end: fullscreenStart.addingTimeInterval(240),
                                      startEvidence: .fullscreen, endEvidence: .interruption, outcome: .skipped)
        var history = BreakHistory()
        history.recordInterval(interrupted)
        history.recordInterval(fullscreen)

        #expect(history.restIntervals(for: .today, referenceDate: start).count == 2)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 240)
        let confirmed = history.correctInterval(id: interrupted.id, with: .bounds(start: start, end: end))
        #expect(confirmed)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 640)
    }

    @Test func lateInputShortensLockPreludeAndKeepsManualCorrection() throws {
        let start = date("2026-06-01", hour: 10)
        let lockedAt = start + 150
        let id = UUID()
        let estimated = RestInterval(id: id, start: start, end: lockedAt,
                                     startEvidence: .inputEstimate, endEvidence: .screenLocked)
        let actual = RestInterval(start: lockedAt, end: lockedAt + 160,
                                  startEvidence: .screenLocked, endEvidence: .screenUnlocked)
        var history = BreakHistory()
        history.recordInterval(estimated)
        history.recordInterval(actual)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 310)

        let shortened = RestInterval(id: id, start: start + 120, end: lockedAt,
                                      startEvidence: .inputEstimate, endEvidence: .screenLocked)
        let didShorten = history.recordInterval(shortened)
        #expect(didShorten)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 190)

        let correction = RestInterval.Correction.bounds(start: start + 90, end: lockedAt)
        history.correctInterval(id: id, with: correction, now: lockedAt + 160)
        let disproved = RestInterval(id: id, start: lockedAt, end: lockedAt,
                                     startEvidence: .inputEstimate, endEvidence: .screenLocked)
        let didRemove = history.recordInterval(disproved)
        #expect(didRemove)
        history = try JSONDecoder().decode(BreakHistory.self, from: JSONEncoder().encode(history))
        let staleReplay = history.recordInterval(shortened)
        #expect(!staleReplay)
        let stored = try #require(history.restIntervals(for: .today, referenceDate: start).first { $0.id == id })
        #expect(stored.start == lockedAt)
        #expect(stored.correction == correction)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 220)

        history.correctInterval(id: id, with: nil)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 160)
    }

    @Test func aBriefPostponedReminderKeepsItsActionWithoutAddingRestTime() throws {
        let start = date("2026-06-01", hour: 10)
        let end = start.addingTimeInterval(0.5)
        let reminder = RestInterval(start: start, end: end, startEvidence: .fullscreen, endEvidence: .explicitAction,
                                    observedFrom: start, observedUntil: end, outcome: .deferred, isReminderOnly: true)
        var history = BreakHistory()
        history.recordInterval(reminder)
        history = try JSONDecoder().decode(BreakHistory.self, from: JSONEncoder().encode(history))

        let saved = try #require(history.restIntervals(for: .today, referenceDate: start).first)
        #expect(saved.outcome == .deferred)
        #expect(saved.observedFrom == start)
        #expect(saved.observedUntil == end)
        #expect(history.aggregateStats(for: .today, referenceDate: start).recordedBreakTime == 0)

        history.correctInterval(id: reminder.id, with: .bounds(start: start.addingTimeInterval(-300), end: start))
        let corrected = history.aggregateStats(for: .today, referenceDate: start)
        #expect(corrected.recordedBreakTime == 300)
        #expect(corrected.totalCompleted == 0)
    }

    @Test func loggedTimeAndDeferralsDoNotCreateOrBreakAStreak() {
        let yesterday = date("2026-06-01", hour: 10)
        let today = date("2026-06-02", hour: 10)
        let tomorrow = date("2026-06-03", hour: 10)
        var history = BreakHistory()
        history.upsert(DailyBreakRecord(dateKey: "2026-06-01", breaksCompleted: 1))
        history.recordInterval(quiet(start: today, seconds: 420))
        var stats = BreakStatistics(date: today)
        stats.breaksDeferred = 1
        history.recordDay(stats, hasActiveSchedule: true)

        #expect(history.aggregateStats(for: .today, referenceDate: yesterday).currentStreak == 1)
        #expect(history.aggregateStats(for: .today, referenceDate: today).currentStreak == 1)
        #expect(history.aggregateStats(for: .today, referenceDate: tomorrow).currentStreak == 0)
        #expect(history.aggregateStats(for: .today, referenceDate: today).totalCompleted == 0)
        #expect(history.aggregateStats(for: .today, referenceDate: today).recordedBreakTime == 420)
    }

    @Test func lateOutcomesStayOnTheirOwnDayAndSurviveQueuedSnapshotsAndReplay() throws {
        let yesterday = date("2026-06-01", hour: 23)
        let today = date("2026-06-02")
        let completedID = UUID()
        let skippedID = UUID()
        var history = BreakHistory()
        var prior = BreakStatistics(date: yesterday)
        prior.breaksCompleted = 1
        prior.breaksSkipped = 1
        history.recordDay(prior, hasActiveSchedule: true)
        let wroteCompletion = history.recordPriorDayCompletion(roundID: completedID, on: yesterday)
        let wroteSkip = history.recordPriorDaySkip(roundID: skippedID, on: yesterday)
        #expect(wroteCompletion)
        #expect(wroteSkip)
        prior.breaksCompleted = 2
        prior.breaksSkipped = 3
        history.recordDay(prior, hasActiveSchedule: true)

        history = try JSONDecoder().decode(BreakHistory.self, from: JSONEncoder().encode(history))
        let repeatedCompletion = history.recordPriorDayCompletion(roundID: completedID, on: yesterday)
        let repeatedSkip = history.recordPriorDaySkip(roundID: skippedID, on: yesterday)
        #expect(!repeatedCompletion)
        #expect(!repeatedSkip)
        let yesterdayStats = history.aggregateStats(for: .today, referenceDate: yesterday)
        let todayStats = history.aggregateStats(for: .today, referenceDate: today)
        #expect(yesterdayStats.totalCompleted == 3)
        #expect(yesterdayStats.totalSkipped == 4)
        #expect(todayStats.totalCompleted == 0)
        #expect(todayStats.totalSkipped == 0)
        let restored = history.restoringLiveCounters(prior)
        #expect(restored.breaksCompleted == 2)
        #expect(restored.breaksSkipped == 3)
    }

    @Test func lateCompletionCanExtendTheCurrentAndBestStreak() {
        let yesterday = date("2026-06-01", hour: 23)
        let today = date("2026-06-02")
        var history = BreakHistory()
        var live = BreakStatistics(date: today)
        live.breaksCompleted = 1
        history.recordDay(live, hasActiveSchedule: true)
        history.recordPriorDayCompletion(roundID: UUID(), on: yesterday)

        let stats = history.aggregateStats(for: .today, referenceDate: today)
        #expect(stats.currentStreak == 2)
        #expect(stats.bestStreak == 2)
    }

    private func date(_ key: String, hour: Int = 0) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: DailyBreakRecord.date(from: key)!)!
    }

    private func quiet(start: Date, seconds: TimeInterval) -> RestInterval {
        RestInterval(start: start, end: start.addingTimeInterval(seconds), startEvidence: .inputEstimate,
                     endEvidence: .inputEstimate)
    }
}
