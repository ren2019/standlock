import Foundation
import StandLockCore
import Testing
@testable import Coordination
@testable import Detection

@MainActor
struct FlexibleBreakProgressTests {
    @Test(arguments: [
        (idle: 120.0, enabled: true, remaining: 180.0),
        (idle: 60.0, enabled: true, remaining: 240.0),
        (idle: 59.0, enabled: true, remaining: 300.0),
        (idle: 120.0, enabled: false, remaining: 300.0),
    ])
    func scheduledBreakCountsOnlyEligibleIdleTime(
        idle: TimeInterval, enabled: Bool, remaining: TimeInterval
    ) async throws {
        let locker = MockLocker()
        let detector = MockDetector()
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: detector, locker: locker)
        defer { coordinator.stop() }
        let preferences = AppPreferences(
            idleDetectionEnabled: enabled,
            workScheduleMode: .flexible,
            flexibleWork: FlexibleWorkSettings(breakInterval: 1800, breakDuration: 300)
        )
        coordinator.start(with: [], preferences: preferences)
        let due = Date().addingTimeInterval(0.05)
        coordinator.startWork(now: due - 1800)
        coordinator.observeRestInput(.available(at: due - idle))

        try #require(await waitUntil { locker.isShowing })
        let progress = try #require(locker.lastFlexibleProgress)
        #expect(progress.targetDuration == 300)
        #expect(progress.creditedDuration == 300 - remaining)
        #expect(locker.lastDuration == remaining)
        #expect(locker.lastWaitsForReturn == true)
        #expect(locker.lastCanPostpone == true)
        #expect(coordinator.localStatus().planState == .breakActive)
    }

    @Test(arguments: [660.0, 720.0])
    func aReturnAfterTheDeadlineCompletesTheRestWithoutAFullscreenReminder(quietDuration: TimeInterval) async {
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: MockDetector(), locker: locker)
        defer { coordinator.stop() }
        let due = Date() - 1
        let returnedAt = due + 0.1
        coordinator.start(with: [], preferences: AppPreferences(
            idleDetectionEnabled: true, workScheduleMode: .flexible,
            flexibleWork: FlexibleWorkSettings(breakInterval: 2400, breakDuration: 660)
        ), now: due - 2400)
        coordinator.startWork(now: due - 2400)
        coordinator.observeRestInput(.available(at: returnedAt - quietDuration))
        coordinator.observeRestInput(.returned(at: returnedAt))
        coordinator.observeRestInput(.returned(at: returnedAt + 0.1))
        var recordedRest: [RestInterval] = []
        coordinator.onRestInterval = { recordedRest.append($0) }

        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: Date())

        #expect(locker.showCount == 0)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.localStatus().nextBreakAt == returnedAt + 2400)
        #expect(recordedRest.count == 1)
        #expect(recordedRest.first?.end == returnedAt)
        #expect(recordedRest.first?.outcome == .completed)
    }

    enum ReturnAtReminder: CaseIterable {
        case afterDeadline, reachesTargetOnReturn, replacesRejectedMovement
    }

    @Test(arguments: ReturnAtReminder.allCases)
    func theScheduledTimerWaitsForARecentReturnBeforeShowingACompletedBreak(scenario: ReturnAtReminder) async throws {
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: MockDetector(), locker: locker)
        defer { coordinator.stop() }
        let due = Date() + 0.05
        let movementAt = due + 0.2
        let movementExpiresAt = movementAt + RestInputRecognition.confirmationWindow
        let returnedAt = scenario == .replacesRejectedMovement ? movementExpiresAt + 0.025 : due + 0.1
        coordinator.start(with: [], preferences: AppPreferences(
            idleDetectionEnabled: true, workScheduleMode: .flexible,
            flexibleWork: FlexibleWorkSettings(breakInterval: 2400, breakDuration: 660)
        ), now: due - 2400)
        coordinator.startWork(now: due - 2400)
        let quietDuration: TimeInterval = scenario == .reachesTargetOnReturn ? 660 : 720
        coordinator.observeRestInput(.available(at: returnedAt - quietDuration))
        var recognition = RestInputRecognition()
        var offeredMovement = false
        var offeredKey = false
        coordinator.onRestInputBoundary = { [weak coordinator] in
            if scenario == .replacesRejectedMovement && !offeredMovement {
                offeredMovement = true
                recognition.observe(earliest: movementAt, latest: movementAt, isIntentional: false)
                    .forEach { coordinator?.observeRestInput($0) }
            } else if !offeredKey, scenario != .replacesRejectedMovement || Date() >= movementExpiresAt {
                offeredKey = true
                recognition.observe(earliest: returnedAt, latest: returnedAt, isIntentional: true)
                    .forEach { coordinator?.observeRestInput($0) }
            }
            recognition.flush(at: Date()).forEach { coordinator?.observeRestInput($0) }
        }

        try #require(await waitUntil { locker.isShowing || coordinator.currentStatistics.breaksCompleted == 1 })
        #expect(locker.showCount == 0)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.localStatus().nextBreakAt == returnedAt + 2400)
    }

    @Test
    func longBreakKeepsItsFifteenMinuteTarget() async throws {
        let locker = MockLocker()
        let detector = MockDetector()
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: detector, locker: locker)
        defer { coordinator.stop() }
        let rhythm = FlexibleWorkSettings(
            breakInterval: 1800, breakDuration: 300,
            repetitionRule: RepetitionRule(shortBreakCount: 3, shortBreakDuration: 300, longBreakDuration: 900)
        )
        coordinator.start(
            with: [], preferences: AppPreferences(workScheduleMode: .flexible, flexibleWork: rhythm),
            restoring: EnforcementState(repetitionIndices: [FlexibleWorkSettings.scheduleID: 3])
        )
        let due = Date().addingTimeInterval(0.05)
        coordinator.startWork(now: due - 1800)
        coordinator.observeRestInput(.available(at: due - 300))

        try #require(await waitUntil { locker.isShowing })
        #expect(locker.lastFlexibleProgress?.targetDuration == 900)
        #expect(locker.lastFlexibleProgress?.creditedDuration == 300)
        #expect(locker.lastDuration == 600)
    }

    @Test
    func aReturnProcessedAfterMidnightStillCompletesTheShortBreakCycle() async throws {
        let midnight = Calendar.current.startOfDay(for: Date() + 86400)
        let due = midnight - 0.2
        let returnedAt = midnight - 0.125
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: MockDetector(), locker: locker)
        defer { coordinator.stop() }
        let preferences = AppPreferences(workScheduleMode: .flexible, flexibleWork: FlexibleWorkSettings(
            breakInterval: 2400, breakDuration: 300,
            repetitionRule: RepetitionRule(shortBreakCount: 3, shortBreakDuration: 300, longBreakDuration: 900)
        ))
        coordinator.start(with: [], preferences: preferences, statistics: BreakStatistics(date: due - 2400),
                          restoring: EnforcementState(repetitionIndices: [FlexibleWorkSettings.scheduleID: 2]),
                          now: due - 2400)
        var priorDayCompletions: [Date] = []
        coordinator.onPriorDayCompletion = { _, completedAt in priorDayCompletions.append(completedAt) }
        coordinator.startWork(now: due - 2400)
        coordinator.observeRestInput(.available(at: due - 350))
        coordinator.observeRestInput(.returned(at: returnedAt))

        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: midnight + 0.25)

        #expect(locker.showCount == 0)
        #expect(priorDayCompletions == [due])
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        let next = try #require(coordinator.localStatus(now: midnight + 1).nextBreakAt)
        #expect(next == returnedAt + 2400)
        coordinator.observeRestInput(.unavailable(at: midnight + 1))
        await coordinator.scheduledBreakDue(at: next, context: .clear, processingAt: next)
        #expect(locker.lastFlexibleProgress?.targetDuration == 900)
    }

    @Test
    func aRestThatFirstQualifiesAfterMidnightUsesTheNewDaysCap() async {
        let midnight = Calendar.current.startOfDay(for: Date() + 86400)
        let due = midnight - 0.125
        let returnedAt = midnight + 0.125
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: MockDetector(), locker: locker)
        defer { coordinator.stop() }
        let preferences = AppPreferences(workScheduleMode: .flexible, flexibleWork: FlexibleWorkSettings(
            breakInterval: 2400, breakDuration: 300, dailyBreakCap: 1
        ))
        coordinator.start(with: [], preferences: preferences, statistics: BreakStatistics(date: due - 2400),
                          now: due - 2400)
        var priorDayCompletions: [Date] = []
        coordinator.onPriorDayCompletion = { _, completedAt in priorDayCompletions.append(completedAt) }
        coordinator.startWork(now: due - 2400)
        coordinator.observeRestInput(.available(at: returnedAt - 300))
        coordinator.observeRestInput(.returned(at: returnedAt))

        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: midnight + 0.5)

        #expect(locker.showCount == 0)
        #expect(priorDayCompletions.isEmpty)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.localStatus(now: midnight + 1).nextBreakAt == nil)
    }

    @Test
    func manuallyStartedBreakBeginsAtZeroProgress() async throws {
        let locker = MockLocker()
        let detector = MockDetector()
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: detector, locker: locker)
        defer { coordinator.stop() }
        let preferences = AppPreferences(
            breakNowDelaySeconds: 5, workScheduleMode: .flexible,
            flexibleWork: FlexibleWorkSettings(breakInterval: 1800, breakDuration: 300)
        )
        coordinator.start(with: [], preferences: preferences)
        coordinator.startWork()
        coordinator.startBreakNow(now: Date() - 5)

        try #require(await waitUntil { locker.isShowing })
        #expect(locker.lastIsScheduledBreak == true)
        #expect(locker.lastFlexibleProgress?.creditedDuration == 0)
        #expect(locker.lastDuration == 300)
    }

    @Test
    func deadlineSeparatesEarlyExitFromReturnConfirmation() async throws {
        let locker = MockLocker()
        let detector = MockDetector()
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: detector, locker: locker)
        var completions = 0
        var statistics: BreakStatistics?
        let listener = Task {
            for await event in coordinator.events {
                if case .breakCompleted = event { completions += 1 }
                if case .statisticsUpdated(let stats) = event { statistics = stats }
            }
        }
        defer {
            coordinator.stop()
            listener.cancel()
        }
        let preferences = AppPreferences(
            workScheduleMode: .flexible,
            flexibleWork: FlexibleWorkSettings(breakInterval: 1800, breakDuration: 300, disciplineLevel: .strict)
        )
        coordinator.start(with: [], preferences: preferences)
        let due = Date().addingTimeInterval(0.05)
        coordinator.startWork(now: due - 1800)
        coordinator.observeRestInput(.available(at: due - 120))

        try #require(await waitUntil { locker.isShowing })
        let progress = try #require(locker.lastFlexibleProgress)
        coordinator.completeActiveBreak(now: progress.deadline - 1)
        coordinator.skipActiveBreak(now: progress.deadline)
        coordinator.postponeActiveBreak(now: progress.deadline)
        #expect(locker.isShowing)
        #expect(coordinator.localStatus().nextBreakAt == nil)
        #expect(completions == 0)

        coordinator.completeActiveBreak(now: progress.deadline)
        coordinator.completeActiveBreak(now: progress.deadline)
        let next = try #require(coordinator.localStatus().nextBreakAt)
        #expect(next == progress.deadline + 1800)
        try #require(await waitUntil { statistics?.breaksCompleted == 1 })
        #expect(statistics?.breaksSkipped == 0)
        #expect(completions == 1)
    }
}
