@testable import Coordination
import Detection
import Foundation
import Scheduling
import StandLockCore
import Testing

@MainActor
struct OrdinaryRestTests {
    @Test(arguments: [WorkScheduleMode.fixed, .flexible], [240.0, 300.0, 420.0])
    func aQuietReturnUsesTheRoundTargetAndOriginalReturnTime(mode: WorkScheduleMode, duration: TimeInterval) throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        coordinator.start(with: [schedule], preferences: AppPreferences(
            idleDetectionEnabled: true, workScheduleMode: mode,
            flexibleWork: FlexibleWorkSettings(breakInterval: 2400, breakDuration: 300)
        ), now: start)
        if mode == .flexible { coordinator.startWork(now: start) }
        let target = coordinator.pendingBreakTarget
        coordinator.observeRestInput(.available(at: start))
        let returnedAt = start + duration
        coordinator.observeRestInput(.returned(at: returnedAt))

        let next = try #require(coordinator.localStatus(now: returnedAt).nextBreakAt)
        if duration >= 300 {
            #expect(coordinator.pendingBreakTarget != target)
            #expect(coordinator.currentStatistics.breaksCompleted == 1)
            #expect(next == returnedAt + 2400)
            let record = try #require(log.records.first)
            #expect(record.recordedRange?.duration == duration)
            #expect(record.startEvidence == .inputEstimate)
            #expect(record.endEvidence == .inputEstimate)
            #expect(record.outcome == .completed)
        } else {
            #expect(coordinator.pendingBreakTarget == target)
            #expect(coordinator.currentStatistics.breaksCompleted == 0)
            #expect(next == start + 2400)
            #expect(log.records.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func aClickAndItsInputCandidateSkipOnlyTheCapturedRound(candidateFirst: Bool) throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        let target = try #require(coordinator.pendingBreakTarget)
        let clickAt = start + 360
        let candidate = RestInputEvent.candidate(at: clickAt, expiresAt: clickAt + 0.35)
        if candidateFirst { coordinator.observeRestInput(candidate) }
        coordinator.skipNextBreak(target: target, now: clickAt)
        if !candidateFirst { coordinator.observeRestInput(candidate) }
        coordinator.observeRestInput(.returned(at: clickAt))
        let nextTarget = try #require(coordinator.pendingBreakTarget)
        coordinator.skipNextBreak(target: target, now: clickAt + 1)

        #expect(nextTarget != target)
        #expect(coordinator.pendingBreakTarget == nextTarget)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(log.records.count == 1)
        #expect(log.records.first?.recordedRange?.duration == 360)
        #expect(log.records.first?.endEvidence == .explicitAction)
    }

    @Test
    func pausingOnReturnKeepsTheOriginalLogThresholdWithoutCompletingTheRound() throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 120)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))

        let pausedAt = start + 180
        coordinator.observeRestInput(.candidate(at: pausedAt, expiresAt: pausedAt + 0.35))
        coordinator.pause(for: 1800, now: pausedAt)
        coordinator.observeRestInput(.returned(at: pausedAt))

        let interval = try #require(log.records.first)
        #expect(log.records.count == 1)
        #expect(interval.recordedRange?.duration == 180)
        #expect(interval.outcome == nil)
        #expect(coordinator.currentStatistics.totalBreaks == 0)
        #expect(coordinator.pendingBreakTarget == nil)
    }

    @Test(arguments: [false, true], [0.0, -0.01])
    func anUnresolvedCandidateWinsEvenWhenTheTimerFiresFirst(timerFirst: Bool, offset: TimeInterval) async throws {
        let (coordinator, _, locker, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let due = Date() + 0.05
        let expiresAt = due + 0.35
        let firstInput = due + offset
        let input = RestInputEvent.candidate(at: firstInput, expiresAt: expiresAt)
        coordinator.start(with: [], preferences: AppPreferences(
            idleDetectionEnabled: true, workScheduleMode: .flexible,
            flexibleWork: FlexibleWorkSettings(breakInterval: 2400, breakDuration: 300, disciplineLevel: .strict)
        ), now: due - 2400)
        coordinator.startWork(now: due - 2400)
        coordinator.observeRestInput(.available(at: due - 300))
        if !timerFirst { coordinator.observeRestInput(input) }
        var candidateDelivered = !timerFirst
        coordinator.onRestInputBoundary = {
            if !candidateDelivered {
                candidateDelivered = true
                coordinator.observeRestInput(input)
            }
            if Date() >= expiresAt { coordinator.observeRestInput(.returned(at: firstInput)) }
        }

        try #require(await waitUntil { log.records.count == 1 || locker.isShowing })
        if offset == 0 {
            #expect(locker.showCount == 0)
            #expect(coordinator.currentStatistics.breaksCompleted == 1)
            #expect(coordinator.localStatus().nextBreakAt == due + 2400)
            #expect(log.records.first?.end == due)
        } else {
            #expect(locker.lastDuration == 300)
            #expect(coordinator.currentStatistics.breaksCompleted == 0)
            #expect(log.records.isEmpty)
        }
        coordinator.onRestInputBoundary = nil
    }

    @Test(arguments: [299.99, 300.0, 300.01])
    func confirmationDoesNotRoundTheFirstInputUpToTheTarget(duration: TimeInterval) throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        let firstInput = start + duration
        coordinator.observeRestInput(.candidate(at: firstInput, expiresAt: start + 300.25))
        coordinator.observeRestInput(.returned(at: firstInput))
        let qualifies = duration >= 300

        #expect(coordinator.currentStatistics.breaksCompleted == (qualifies ? 1 : 0))
        #expect(coordinator.localStatus().nextBreakAt == (qualifies ? firstInput : start) + 2400)
        #expect(log.records.first?.end == (qualifies ? firstInput : nil))
    }

    @Test
    func theWorkWindowClipsCreditWithoutClippingTheLoggedInterval() throws {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: Date() + 86400)
        let windowStart = try #require(calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day))
        let start = windowStart - 300
        let schedule = Schedule(name: "Morning", days: .everyDay,
            windows: [TimeWindow(startHour: 9, startMinute: 0, endHour: 12, endMinute: 0)],
            breakInterval: 2400, breakDuration: 300)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = RestLog()
        coordinator.onRestInterval = { log.records.append($0) }
        defer { coordinator.stop() }
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        coordinator.observeRestInput(.returned(at: windowStart + 60))

        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.localStatus(now: windowStart + 60).nextBreakAt == windowStart + 2400)
        #expect(log.records.first?.recordedRange?.duration == 360)
    }

    @Test(arguments: [299.99, 300.0, 420.0])
    func lunchUsesTheUnownedThresholdRegardlessOfTheAfternoonTarget(duration: TimeInterval) throws {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: Date() + 86400)
        let start = try #require(calendar.date(bySettingHour: 12, minute: 5, second: 0, of: day))
        let afternoon = Schedule(name: "Afternoon", days: .everyDay,
            windows: [TimeWindow(startHour: 13, startMinute: 0, endHour: 18, endMinute: 0)],
            breakInterval: 2400, breakDuration: 600)
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        let log = RestLog()
        coordinator.onRestInterval = { log.records.append($0) }
        defer { coordinator.stop() }

        coordinator.start(with: [afternoon], preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        let originalTarget = coordinator.pendingBreakTarget
        coordinator.observeRestInput(.available(at: start))
        coordinator.observeRestInput(.returned(at: start + duration))

        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.pendingBreakTarget == originalTarget)
        #expect(log.records.count == (duration >= 300 ? 1 : 0))
        #expect(log.records.first?.scheduleID == nil)
    }

    @Test
    func manualReturnMergesFullscreenAndQuietUntilTheAction() async throws {
        let (coordinator, scheduler, locker, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let due = Date() + 0.05
        let quietSince = due - 180
        scheduler.nextBreakTimeToReturn = due
        scheduler.nextBreakAfter = nil
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        coordinator.start(with: [schedule], preferences: AppPreferences(
            idleDetectionEnabled: false, waitForBreakReturn: true
        ), now: due - 2400)
        coordinator.observeRestInput(.available(at: quietSince))
        try #require(await waitUntil { locker.isShowing })
        let shownAt = try #require(locker.lastShownAt)
        scheduler.nextBreakAfter = { $0 + 2400 }
        coordinator.observeRestInput(.returned(at: shownAt + 240))
        coordinator.observeRestInput(.returned(at: shownAt + 420))
        #expect(log.records.isEmpty)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)

        let actionAt = shownAt + 421
        coordinator.completeActiveBreak(now: actionAt)
        coordinator.completeActiveBreak(now: actionAt + 1)
        let record = try #require(log.records.first)
        #expect(log.records.count == 1)
        #expect(record.start == quietSince)
        #expect(record.end == actionAt)
        #expect(record.endEvidence == .explicitAction)
        #expect(record.observedUntil == actionAt)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.localStatus().nextBreakAt == actionAt + 2400)
    }

    @Test(arguments: [119.95, 120.0, 120.01])
    func anAutomaticCloseUsesTheFirstReturnAtAnInclusiveTailBoundary(delay: TimeInterval) async throws {
        let (coordinator, scheduler, locker, log) = coordinatorWithInterval()
        let due = Date() + 0.05
        scheduler.nextBreakAfter = nil
        scheduler.nextBreakTimeToReturn = due
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: false), now: due - 2400)
        coordinator.observeRestInput(.available(at: due - 180))
        try #require(await waitUntil { locker.isShowing })
        let closed = try #require(locker.lastShownAt) + 300
        coordinator.completeActiveBreak(now: closed, automatically: true)
        #expect(log.records.isEmpty)
        #expect(coordinator.captureEnforcementState().waitingForRestReturn != nil)
        let firstReturn = closed + delay
        scheduler.nextBreakAfter = { $0 + 2400 }
        coordinator.observeRestInput(.candidate(at: firstReturn, expiresAt: firstReturn + 0.35))
        coordinator.observeRestInput(.returned(at: firstReturn))

        let record = try #require(log.records.first)
        #expect(record.observedUntil == closed)
        #expect(record.end == (delay <= 120 ? firstReturn : closed))
        #expect(record.endEvidence == (delay <= 120 ? .inputEstimate : .unknown))
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.localStatus().nextBreakAt == firstReturn + 2400)
        #expect(coordinator.captureEnforcementState().waitingForRestReturn == nil)
    }

    @Test
    func aRelaunchPreservesSettlementAndAnchorsAtTheMuchLaterReturn() async throws {
        let (original, scheduler, locker, log) = coordinatorWithInterval()
        let due = Date() + 0.05
        scheduler.nextBreakAfter = nil
        scheduler.nextBreakTimeToReturn = due
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        let preferences = AppPreferences(idleDetectionEnabled: false)
        original.start(with: [schedule], preferences: preferences, now: due - 2400)
        original.observeRestInput(.available(at: due - 180))
        try #require(await waitUntil { locker.isShowing })
        let closed = try #require(locker.lastShownAt) + 300
        original.completeActiveBreak(now: closed, automatically: true)
        let stats = original.currentStatistics
        let encoded = try JSONEncoder().encode(original.captureEnforcementState())
        original.stop()

        let state = try JSONDecoder().decode(EnforcementState.self, from: encoded)
        let (reopened, _, _, _) = coordinatorWithInterval()
        reopened.onRestInterval = { log.records.append($0) }
        defer { reopened.stop() }
        reopened.start(with: [schedule], preferences: preferences, statistics: stats, restoring: state, now: closed + 60)
        #expect(log.records.first?.end == closed)
        #expect(log.records.first?.endEvidence == .unknown)
        reopened.observeRestInput(.available(at: closed + 60))
        #expect(reopened.localStatus().nextBreakAt == nil)

        let returned = closed + 4500
        reopened.observeRestInput(.returned(at: returned))
        reopened.observeRestInput(.returned(at: returned))
        #expect(reopened.localStatus().nextBreakAt == returned + 2400)
        let isSameDay = Calendar.current.isDate(stats.date, inSameDayAs: returned)
        #expect(reopened.currentStatistics.breaksCompleted == (isSameDay ? 1 : 0))
        #expect(reopened.captureEnforcementState().dailyBreakCounts[schedule.id] == (isSameDay ? 1 : nil))
        #expect(log.records.count == 1)
    }

    @Test(arguments: [false, true])
    func overlappingSuspensionsSettleOnceUsingCountdownProgress(completed: Bool) async throws {
        let (coordinator, scheduler, locker, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let due = Date() + 0.05
        scheduler.nextBreakAfter = nil
        scheduler.nextBreakTimeToReturn = due
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        coordinator.start(with: [schedule], preferences: AppPreferences(
            idleDetectionEnabled: false, waitForBreakReturn: true
        ), now: due - 2400)
        coordinator.observeRestInput(.available(at: due - 180))
        try #require(await waitUntil { locker.isShowing })
        let shown = try #require(locker.lastShownAt)
        let interrupted = shown + (completed ? 301 : 120)
        coordinator.handleScreenLock(now: interrupted)
        coordinator.handleSystemSleep(now: interrupted + 1)
        coordinator.handleSystemWake(now: interrupted + 300)
        coordinator.observeRestInput(.returned(at: interrupted + 302))
        #expect(coordinator.localStatus().nextBreakAt == nil)
        #expect(coordinator.currentStatistics.breaksCompleted == (completed ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == (completed ? 0 : 1))
        #expect(log.records.count == 1)
        #expect(log.records.first?.end == interrupted)
        #expect(log.records.first?.endEvidence == .interruption)
        #expect(log.records.first?.recordedRange != nil)

        scheduler.nextBreakAfter = { $0 + 2400 }
        coordinator.handleScreenUnlock(now: interrupted + 310)
        let returned = interrupted + 320
        coordinator.observeRestInput(.returned(at: returned))
        #expect(coordinator.localStatus().nextBreakAt == (completed ? returned : interrupted + 310) + 2400)
        #expect(log.records.count == 1)
    }

    @Test
    func aGapInvalidatesEarlierQuietEvenWithAnIdleDetectorReading() async throws {
        let (coordinator, scheduler, locker, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let due = Date() + 0.05
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        scheduler.nextBreakAfter = nil
        scheduler.nextBreakTimeToReturn = due
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true), now: due - 2400)
        coordinator.observeRestInput(.available(at: due - 600))
        coordinator.observeRestInput(.candidate(at: due - 200, expiresAt: due - 199.65))
        coordinator.observeRestInput(.unavailable(at: due - 199.9))
        coordinator.observeRestInput(.available(at: due - 30))
        await coordinator.scheduledBreakDue(at: due, context: DetectionContext(idleDuration: 600))

        #expect(locker.isShowing)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(log.records.first?.recordedRange == nil)
        #expect(log.records.first?.endEvidence == .interruption)
    }

    @Test
    func pomodoroDoesNotBorrowActivityAcrossEitherEndOfTheSession() {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [], preferences: AppPreferences(), now: start)
        coordinator.observeRestInput(.available(at: start))
        coordinator.observeRestInput(.candidate(at: start + 100, expiresAt: start + 100.35))
        coordinator.startPomodoro(.standard, level: .gentle, now: start + 100.1)
        coordinator.observeRestInput(.returned(at: start + 720))
        let ended = start + 1080
        coordinator.stopPomodoro(now: ended)
        coordinator.observeRestInput(.returned(at: ended + 120))
        #expect(log.records.isEmpty)
        coordinator.observeRestInput(.returned(at: ended + 420))
        #expect(log.records.first?.recordedRange?.duration == 300)
        #expect(log.records.first?.scheduleID == nil)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
    }

    @Test(arguments: [false, true])
    func aRejectedMidnightCandidateSettlesTheOriginalDay(rolloverFirst: Bool) async throws {
        let midnight = Calendar.current.startOfDay(for: Date() + 86400)
        let due = midnight - 0.1
        let ended = midnight + 0.2
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let schedule = Schedule(name: "Night shift", days: .everyDay,
            windows: [TimeWindow(startHour: 22, startMinute: 0, endHour: 5, endMinute: 0)],
            breakInterval: 2400, breakDuration: 300, dailyBreakCap: 1)
        var priorCompletions: [(id: UUID, date: Date)] = []
        coordinator.onPriorDayCompletion = { priorCompletions.append(($0, $1)) }
        let workStart = due - 2400
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true),
                          statistics: BreakStatistics(date: workStart), now: workStart)
        let original = try #require(coordinator.pendingBreakTarget)
        coordinator.observeRestInput(.available(at: due - 360))
        coordinator.observeRestInput(.candidate(at: due - 0.05, expiresAt: ended))
        if rolloverFirst { coordinator.refreshDailyRollover(now: ended) }
        coordinator.observeRestInput(.rejected(at: due - 0.05))
        if !rolloverFirst { coordinator.refreshDailyRollover(now: ended) }
        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: ended)
        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: ended)

        #expect(priorCompletions.count == 1)
        #expect(priorCompletions.first?.id == original)
        #expect(priorCompletions.first?.date == due)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.captureEnforcementState().dailyBreakCounts[schedule.id] == nil)
        #expect(coordinator.captureEnforcementState().waitingForRestReturn?.roundID == original)

        let returned = midnight + 600
        coordinator.observeRestInput(.returned(at: returned))
        #expect(coordinator.localStatus(now: returned).nextBreakAt == returned + 2400)
        #expect(log.records.first?.end == returned)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
    }

    @Test
    func aLaterInputDeliveredBeforeTheDueCallbackKeepsTheEvidenceAtTheDeadline() async throws {
        let (coordinator, scheduler, locker, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let due = Date() + 0.05
        let later = due + 0.01
        let start = due - 2400
        scheduler.nextBreakTimeToReturn = due
        scheduler.nextBreakAfter = nil
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: due - 300))
        coordinator.observeRestInput(.returned(at: later))
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        scheduler.nextBreakAfter = { $0 + 2400 }
        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: due + 0.4)

        #expect(!locker.isShowing)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.localStatus(now: later).nextBreakAt == later + 2400)
        #expect(log.records.first?.end == later)
    }

    @Test
    func anImmediatePostponeRemembersTheReminderWithoutCreditingTime() async throws {
        let (coordinator, scheduler, locker, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let due = Date() + 0.05
        scheduler.nextBreakAfter = nil
        scheduler.nextBreakTimeToReturn = due
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        coordinator.start(with: [schedule], preferences: AppPreferences(postponeReturnDelay: 600), now: due - 2400)
        coordinator.observeRestInput(.available(at: due - 10))
        let round = coordinator.pendingBreakTarget
        try #require(await waitUntil { locker.isShowing })
        let shownAt = try #require(locker.lastShownAt)
        coordinator.postponeActiveBreak(now: shownAt + 0.01)
        let recorded = try #require(log.records.first)

        #expect(coordinator.pendingBreakTarget == round)
        #expect(coordinator.currentStatistics.breaksDeferred == 1)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(recorded.outcome == .deferred)
        #expect(recorded.isReminderOnly == true)
        #expect(recorded.recordedRange == nil)
    }

    @Test(arguments: [false, true])
    func aSharingConditionStaysAttachedToTheDeferredRound(sharingFirst: Bool) async throws {
        let now = Date()
        let due = now + 0.05
        let scheduler = MockScheduler()
        scheduler.nextBreakAfter = { $0 + 2400 }
        let detector = MockDetector()
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: detector, locker: locker,
                                           deferralPollingInterval: 0.02)
        defer { coordinator.stop() }
        detector.contextToReturn = sharingFirst ? DetectionContext(screenSharingActive: true)
            : DetectionContext(cameraActive: true)
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300, dailyBreakCap: 1)
        coordinator.start(with: [schedule], preferences: AppPreferences(
            cameraDetection: .deferBreak, screenSharingDetectionEnabled: true,
            screenSharingPostDeferral: .skipBreak, idleDetectionEnabled: true
        ), now: due - 2400)
        let round = try #require(coordinator.pendingBreakTarget)
        coordinator.observeRestInput(.available(at: due - 360))

        var reasons: [DeferralReason] = []
        let listener = Task {
            for await event in coordinator.events {
                if case .breakDeferred(let reason, _) = event { reasons.append(reason) }
            }
        }
        defer { listener.cancel() }
        let first: DeferralReason = sharingFirst ? .screenSharing : .cameraActive
        let second: DeferralReason = sharingFirst ? .cameraActive : .screenSharing
        try #require(await waitUntil { reasons.contains(first) })
        detector.contextToReturn = sharingFirst ? DetectionContext(cameraActive: true)
            : DetectionContext(screenSharingActive: true)
        try #require(await waitUntil { reasons.contains(second) })

        coordinator.observeRestInput(.returned(at: Date()))
        #expect(coordinator.pendingBreakTarget == round)
        detector.contextToReturn = .clear
        try #require(await waitUntil { coordinator.pendingBreakTarget != round })
        #expect(!locker.isShowing)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.captureEnforcementState().dailyBreakCounts[schedule.id] == nil)
        #expect(coordinator.captureEnforcementState().cycleIndices[schedule.id] == 1)
    }

    private final class RestLog {
        var records: [RestInterval] = []
    }

    private func coordinatorWithInterval() -> (
        BreakCoordinator, MockScheduler, MockLocker, RestLog
    ) {
        let scheduler = MockScheduler()
        scheduler.nextBreakAfter = { $0 + 2400 }
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: locker)
        let log = RestLog()
        coordinator.onRestInterval = { log.records.append($0) }
        return (coordinator, scheduler, locker, log)
    }
}
