@testable import Coordination
@testable import Detection
import Foundation
import Scheduling
import StandLockCore
import Testing

@MainActor
struct OrdinaryRestTests {
    @Test(arguments: [WorkScheduleMode.fixed, .flexible], [240.0, 300.0, 420.0])
    func aQuietReturnUsesTheRoundTargetAndOriginalReturnTime(mode: WorkScheduleMode, duration: TimeInterval) async throws {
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
        if duration >= 300 { try #require(await waitUntil { coordinator.currentStatistics.breaksCompleted == 1 }) }

        let next = try #require(coordinator.localStatus(now: returnedAt).nextBreakAt)
        #expect(coordinator.localStatus(now: returnedAt).continuousWorkStartedAt == (duration >= 300 ? returnedAt : start))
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
    func aClickAndItsConfirmedReturnSkipOnlyTheCapturedRound(returnFirst: Bool) async throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        let target = try #require(coordinator.pendingBreakTarget)
        let clickAt = start + 360
        let interaction = try #require(coordinator.beginRoundInteraction(target: target, at: clickAt))
        let candidate = RestInputEvent.candidate(at: clickAt, expiresAt: clickAt + 0.35)
        if returnFirst {
            coordinator.observeRestInput(candidate)
            coordinator.observeRestInput(.returned(at: clickAt))
            try await Task.sleep(for: .milliseconds(500))
            #expect(coordinator.currentStatistics.totalBreaks == 0)
        }
        coordinator.skipNextBreak(target: target, now: clickAt)
        coordinator.finishRoundInteraction(interaction)
        if !returnFirst {
            coordinator.observeRestInput(candidate)
            coordinator.observeRestInput(.returned(at: clickAt))
        }
        let nextTarget = try #require(coordinator.pendingBreakTarget)
        coordinator.skipNextBreak(target: target, now: clickAt + 1)
        await Task.yield()

        #expect(nextTarget != target)
        #expect(coordinator.pendingBreakTarget == nextTarget)
        #expect(coordinator.localStatus(now: clickAt).nextBreakAt == clickAt + 2400)
        #expect(coordinator.localStatus(now: clickAt).continuousWorkStartedAt == start)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(log.records.count == 1)
        #expect(log.records.first?.recordedRange?.duration == 360)
        #expect(log.records.first?.endEvidence == .explicitAction)
    }

    @Test
    func cancellingTheInteractionStillCreditsTheConfirmedReturn() throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        let round = try #require(coordinator.pendingBreakTarget)
        let returned = start + 360
        let press = try #require(coordinator.beginRoundInteraction(target: round, at: returned))
        coordinator.observeRestInput(.returned(at: returned))

        #expect(coordinator.currentStatistics.totalBreaks == 0)
        coordinator.finishRoundInteraction(press)
        coordinator.finishRoundInteraction(press)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.localStatus(now: returned).nextBreakAt == returned + 2400)
        #expect(log.records.count == 1)
    }

    @Test
    func lossOfObservationAfterReturnKeepsTheCreditAndAnchor() async throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))

        let returned = start + 360
        coordinator.observeRestInput(.returned(at: returned))
        coordinator.observeRestInput(.unavailable(at: returned + 0.1))

        try #require(await waitUntil { coordinator.currentStatistics.breaksCompleted == 1 })
        #expect(coordinator.localStatus(now: returned).nextBreakAt == returned + 2400)
        #expect(log.records.count == 1)
        #expect(log.records.first?.recordedRange?.duration == 360)
    }

    enum ReturnBeforeLock: CaseIterable {
        case beforeReminder, afterReminder, qualifiesAfterReminder, shortRestAfterReminder
    }

    @Test(arguments: [WorkScheduleMode.fixed, .flexible], ReturnBeforeLock.allCases.flatMap { timing in
        [false, true].map { (timing, $0) }
    })
    func lockingAfterConfirmedReturnSettlesEligibleRestOnce(
        mode: WorkScheduleMode, scenario: (ReturnBeforeLock, Bool)
    ) async throws {
        let (timing, pressed) = scenario
        let start = Calendar.current.startOfDay(for: Date()) + 12 * 3600
        let (coordinator, _, locker, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let preferences = AppPreferences(idleDetectionEnabled: true, workScheduleMode: mode,
            flexibleWork: FlexibleWorkSettings(breakInterval: 2400, breakDuration: 300))
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)], preferences: preferences,
                          statistics: BreakStatistics(date: start), now: start)
        if mode == .flexible { coordinator.startWork(now: start) }
        let due = try #require(coordinator.localStatus(now: start).nextBreakAt)
        let returned = timing == .beforeReminder ? start + 360 : due + 0.1
        let completed = timing != .shortRestAfterReminder
        let quietTime: TimeInterval = switch timing {
        case .beforeReminder, .afterReminder: 360
        case .qualifiesAfterReminder: 300.05
        case .shortRestAfterReminder: 240
        }
        coordinator.observeRestInput(.available(at: returned - quietTime))
        let round = try #require(coordinator.pendingBreakTarget)
        let interaction = pressed ? coordinator.beginRoundInteraction(target: round, at: returned) : nil
        coordinator.observeRestInput(.returned(at: returned))
        let locked = returned + 0.1
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenLock(now: returned + 0.2)
        if let interaction { coordinator.finishRoundInteraction(interaction) }
        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: returned + 0.25)

        #expect(coordinator.currentStatistics.breaksCompleted == (completed ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(locker.showCount == 0)
        #expect(coordinator.localStatus(now: returned + 1).nextBreakAt == nil)
        #expect(log.records.count == (completed ? 1 : 0))
        if completed {
            #expect(log.records.first?.end == returned)
            #expect(log.records.first?.outcome == .completed)
        }

        let unlocked = returned + 10
        coordinator.handleScreenUnlock(now: unlocked)
        #expect(coordinator.currentStatistics.breaksCompleted == (completed ? 1 : 0))
        #expect(log.records.filter { $0.outcome == .completed }.count == (completed ? 1 : 0))
        let lock = try #require(log.records.first { $0.startEvidence == .screenLocked })
        #expect(lock.recordedRange == DateInterval(start: locked, end: unlocked))
        #expect(lock.endEvidence == .screenUnlocked)
    }

    @Test
    func aShortPressThatCrossesTheThresholdDoesNotExtendTheRest() throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        let round = try #require(coordinator.pendingBreakTarget)
        let pressed = start + 299.95
        let released = start + 300.05
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: pressed))
        coordinator.observeRestInput(.candidate(at: pressed, expiresAt: pressed + 0.35))
        coordinator.skipNextBreak(target: round, now: released)
        coordinator.finishRoundInteraction(interaction)
        coordinator.observeRestInput(.returned(at: pressed))

        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(log.records.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func skipWaitsForEarlierInputBeforeRecordingRest(confirms: Bool, candidateFirst: Bool) async throws {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        let round = try #require(coordinator.pendingBreakTarget)
        let moved = start + 299.95
        let pressed = start + 300.05
        let candidate = RestInputEvent.candidate(at: moved, expiresAt: moved + 0.35)
        if candidateFirst {
            coordinator.observeRestInput(candidate)
        } else {
            coordinator.onRestInputBoundary = {}
        }
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: pressed))
        coordinator.skipNextBreak(target: round, now: pressed + 0.05)
        coordinator.finishRoundInteraction(interaction)

        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.pendingBreakTarget != round)
        #expect(log.records.isEmpty)
        if !candidateFirst { coordinator.observeRestInput(candidate) }
        coordinator.observeRestInput(confirms ? .returned(at: moved) : .rejected(at: moved))
        #expect(log.records.isEmpty)
        if !confirms {
            try #require(await waitUntil { !log.records.isEmpty })
            #expect(log.records.count == 1)
            #expect(log.records.first?.end == pressed)
            #expect(log.records.first?.endEvidence == .explicitAction)
            #expect(log.records.first?.outcome == .skipped)
        }
    }

    @Test(arguments: [false, true])
    func skipWaitsForTheCandidateAfterARejection(skipFirst: Bool) throws {
        let start = Date()
        let weakMovement = start + 299.60
        let intentionalInput = start + 299.99
        let pressed = start + 300.05
        let released = start + 300.10
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        let round = try #require(coordinator.pendingBreakTarget)
        var recognition = RestInputRecognition()
        for event in recognition.observe(earliest: weakMovement, latest: weakMovement, isIntentional: false) {
            coordinator.observeRestInput(event)
        }

        let replacement = recognition.observe(earliest: intentionalInput, latest: intentionalInput, isIntentional: true)
        if !skipFirst {
            for event in replacement { coordinator.observeRestInput(event) }
        }
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: pressed))
        coordinator.skipNextBreak(target: round, now: released)
        coordinator.finishRoundInteraction(interaction)
        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.pendingBreakTarget != round)
        if skipFirst {
            for event in replacement { coordinator.observeRestInput(event) }
        }
        for event in recognition.flush(at: released + 1) {
            coordinator.observeRestInput(event)
        }

        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(log.records.isEmpty)
    }

    private enum SkipObservationBoundary: CaseIterable {
        case uninterrupted, lockAfterPress, lockBeforePress, earlierInputDeliveredAfterLock
        case returnBeforeMonitoringGap, returnAfterMonitoringGap
    }

    @Test(arguments: SkipObservationBoundary.allCases)
    private func lockingAroundSkipPreservesTheObservedRest(boundary: SkipObservationBoundary) async throws {
        let start = Calendar.current.startOfDay(for: Date() + 86400) + 3600
        let weakMovement = start + 359.60
        let pressed = start + 360.05
        let released = start + 360.10
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        coordinator.observeRestInput(.candidate(at: weakMovement, expiresAt: weakMovement + 0.35))
        let round = try #require(coordinator.pendingBreakTarget)
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: pressed))
        coordinator.skipNextBreak(target: round, now: released)
        coordinator.finishRoundInteraction(interaction)
        coordinator.observeRestInput(.rejected(at: weakMovement))
        #expect(log.records.isEmpty)

        let end: Date
        let evidence: RestInterval.Evidence
        switch boundary {
        case .uninterrupted:
            end = pressed
            evidence = .explicitAction
        case .lockAfterPress:
            coordinator.handleScreenLock(now: start + 360.20)
            end = pressed
            evidence = .explicitAction
        case .lockBeforePress:
            end = start + 360
            coordinator.handleScreenLock(now: end)
            evidence = .interruption
        case .earlierInputDeliveredAfterLock:
            coordinator.handleScreenLock(now: start + 360.20)
            end = start + 359.99
            coordinator.observeRestInput(.candidate(at: end, expiresAt: end + 0.35))
            coordinator.observeRestInput(.returned(at: end))
            evidence = .inputEstimate
        case .returnBeforeMonitoringGap, .returnAfterMonitoringGap:
            let gap = start + 360
            coordinator.observeRestInput(.unavailable(at: gap))
            let wasObserved = boundary == .returnBeforeMonitoringGap
            let returned = gap + (wasObserved ? -0.01 : 0.01)
            coordinator.observeRestInput(.returned(at: returned))
            end = wasObserved ? returned : gap
            evidence = wasObserved ? .inputEstimate : .interruption
        }

        try #require(await waitUntil { !log.records.isEmpty })
        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(log.records.count == 1)
        let interval = try #require(log.records.first)
        #expect(interval.start == start)
        #expect(interval.end == end)
        #expect(interval.endEvidence == evidence)
        #expect(interval.outcome == .skipped)

        var history = BreakHistory()
        history.recordInterval(interval)
        let recorded = history.aggregateStats(for: .today, referenceDate: released).recordedBreakTime
        let expectedDuration = evidence == .interruption ? 0 : end.timeIntervalSince(start)
        #expect(recorded == expectedDuration)
    }

    @Test
    func releaseRechecksCameraBeforeShowingTheHeldReminder() async throws {
        let start = Date()
        let due = start + 60
        let scheduler = MockScheduler()
        scheduler.nextBreakTimeToReturn = due
        let detector = MockDetector()
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: detector, locker: locker)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 60, breakDuration: 300)],
                          preferences: AppPreferences(cameraDetection: .deferBreak, idleDetectionEnabled: false), now: start)
        let round = try #require(coordinator.pendingBreakTarget)
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: start))
        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: due)
        detector.contextToReturn = DetectionContext(cameraActive: true)
        coordinator.finishRoundInteraction(interaction)

        try #require(await waitUntil { locker.isShowing || coordinator.currentStatistics.breaksDeferred == 1 })
        #expect(!locker.isShowing)
        #expect(coordinator.currentStatistics.breaksDeferred == 1)
        #expect(coordinator.pendingBreakTarget == round)
    }

    private enum MidnightInputOrder: CaseIterable {
        case candidateAndConfirmationFirst, candidateFirst, rolloverFirst, replacementAfterRollover
    }

    @Test(arguments: MidnightInputOrder.allCases)
    private func dailyRolloverKeepsTheReturnForThePreviousDay(order: MidnightInputOrder) async throws {
        let midnight = Calendar.current.startOfDay(for: Date() + 86400)
        let returned = midnight - (order == .replacementAfterRollover ? 0.01 : 0.2)
        let start = returned - 360
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let schedule = Schedule(name: "Night shift", days: .everyDay,
            windows: [TimeWindow(startHour: 22, startMinute: 0, endHour: 5, endMinute: 0)],
            breakInterval: 2400, breakDuration: 300, dailyBreakCap: 1)
        var completions: [Date] = []
        coordinator.onPriorDayCompletion = { _, date in completions.append(date) }
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true),
                          statistics: BreakStatistics(date: start), now: start)

        let round = try #require(coordinator.pendingBreakTarget)
        coordinator.observeRestInput(.available(at: start))
        var recognition = RestInputRecognition()
        if order == .replacementAfterRollover {
            let weakMovement = returned - 0.38
            recognition.observe(earliest: weakMovement, latest: weakMovement, isIntentional: false)
                .forEach(coordinator.observeRestInput)
        }
        let candidate = recognition.observe(earliest: returned, latest: returned, isIntentional: true)
        let confirmation = recognition.flush(at: midnight + 1)
        let candidateFirst = order == .candidateAndConfirmationFirst || order == .candidateFirst
        if candidateFirst { candidate.forEach(coordinator.observeRestInput) }
        if order == .candidateAndConfirmationFirst { confirmation.forEach(coordinator.observeRestInput) }

        coordinator.refreshDailyRollover(now: midnight + 0.02)
        #expect(coordinator.pendingBreakTarget == round)
        if !candidateFirst { candidate.forEach(coordinator.observeRestInput) }
        if order != .candidateAndConfirmationFirst { confirmation.forEach(coordinator.observeRestInput) }

        try #require(await waitUntil { !completions.isEmpty })
        #expect(completions == [returned])
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.captureEnforcementState().dailyBreakCounts[schedule.id] == nil)
        #expect(log.records.first?.end == returned)
        #expect(coordinator.localStatus(now: midnight).nextBreakAt == returned + 2400)
    }

    @Test
    func midnightRearmsAfterFlushingInputsWhenThereIsNoEarlierReturn() async throws {
        let midnight = Calendar.current.startOfDay(for: Date() + 86400)
        let start = midnight - 360
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let schedule = Schedule(name: "Night shift", days: .everyDay,
            windows: [TimeWindow(startHour: 22, startMinute: 0, endHour: 5, endMinute: 0)],
            breakInterval: 2400, breakDuration: 300)
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true),
                          statistics: BreakStatistics(date: start), now: start)
        coordinator.observeRestInput(.available(at: start))
        let round = try #require(coordinator.pendingBreakTarget)
        var flushes = 0
        coordinator.onRestInputBoundary = { flushes += 1 }

        coordinator.refreshDailyRollover(now: midnight)
        #expect(coordinator.pendingBreakTarget == round)
        try #require(await waitUntil { coordinator.pendingBreakTarget != round })

        #expect(flushes == 1)
        #expect(coordinator.localStatus(now: midnight).nextBreakAt == midnight + 2400)
        #expect(log.records.isEmpty)
    }

    @Test
    func rejectionAfterMidnightResumesTheNewDaysSchedule() async throws {
        let midnight = Calendar.current.startOfDay(for: Date() + 86400)
        let start = midnight - 360
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let schedule = Schedule(name: "Night shift", days: .everyDay,
            windows: [TimeWindow(startHour: 22, startMinute: 0, endHour: 5, endMinute: 0)],
            breakInterval: 2400, breakDuration: 300)
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true),
                          statistics: BreakStatistics(date: start), now: start)
        let round = try #require(coordinator.pendingBreakTarget)
        coordinator.observeRestInput(.available(at: start))
        coordinator.observeRestInput(.candidate(at: midnight - 0.2, expiresAt: midnight + 0.15))
        coordinator.refreshDailyRollover(now: midnight)
        #expect(coordinator.pendingBreakTarget == round)

        coordinator.observeRestInput(.rejected(at: midnight - 0.2))
        #expect(coordinator.pendingBreakTarget == round)
        try #require(await waitUntil { coordinator.pendingBreakTarget != round })
        #expect(coordinator.localStatus(now: midnight).nextBreakAt == midnight + 2400)
        #expect(coordinator.currentStatistics.totalBreaks == 0)
        #expect(log.records.isEmpty)
    }

    @Test
    func breakNowKeepsItsCountdownWhenTheMidnightPressEnds() throws {
        let midnight = Calendar.current.startOfDay(for: Date() + 86400)
        let start = midnight - 360
        let (coordinator, _, _, _) = coordinatorWithInterval()
        defer { coordinator.stop() }
        let schedule = Schedule(name: "Night shift", days: .everyDay,
            windows: [TimeWindow(startHour: 22, startMinute: 0, endHour: 5, endMinute: 0)],
            breakInterval: 2400, breakDuration: 300)
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true),
                          statistics: BreakStatistics(date: start), now: start)
        let round = try #require(coordinator.pendingBreakTarget)
        coordinator.observeRestInput(.available(at: start))
        coordinator.observeRestInput(.candidate(at: midnight - 0.2, expiresAt: midnight + 0.15))
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: midnight - 0.1))
        coordinator.refreshDailyRollover(now: midnight)
        let released = midnight + 0.05
        coordinator.startBreakNow(target: round, now: released)
        coordinator.finishRoundInteraction(interaction)
        coordinator.observeRestInput(.rejected(at: midnight - 0.2))

        #expect(coordinator.pendingBreakTarget == round)
        #expect(coordinator.localStatus(now: released).nextBreakAt == released + 5)
    }

    @Test
    func releasingTheMidnightPressUsesTheNewDaysFirstInterval() throws {
        let midnight = Calendar.current.startOfDay(for: Date() + 86400)
        let start = midnight - 120
        let coordinator = BreakCoordinator(scheduler: ScheduleEvaluator(), detector: MockDetector(), locker: MockLocker())
        defer { coordinator.stop() }
        let schedule = Schedule(name: "Night shift", days: .everyDay,
            windows: [TimeWindow(startHour: 22, startMinute: 0, endHour: 5, endMinute: 0)],
            breakInterval: 600, breakDuration: 300, intervalCycle: [
                IntervalStep(duration: 600, label: "First"), IntervalStep(duration: 1200, label: "Second"),
            ])
        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: true),
                          statistics: BreakStatistics(date: start),
                          restoring: EnforcementState(cycleIndices: [schedule.id: 1]), now: start)
        #expect(coordinator.localStatus(now: start).nextBreakAt == midnight + 1080)
        let round = try #require(coordinator.pendingBreakTarget)
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: midnight - 0.1))
        coordinator.refreshDailyRollover(now: midnight)
        #expect(coordinator.pendingBreakTarget == round)
        coordinator.finishRoundInteraction(interaction)

        #expect(coordinator.pendingBreakTarget != round)
        #expect(coordinator.localStatus(now: midnight).nextBreakAt == midnight + 600)
    }

    @Test(arguments: [false, true])
    func skippingAfterTheDueTimeKeepsTheConfirmedReturnInHistory(deliverReminder: Bool) async throws {
        let due = Date() + 10
        let returned = due + 0.1
        let (coordinator, scheduler, locker, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        scheduler.nextBreakAfter = nil
        scheduler.nextBreakTimeToReturn = due
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: due - 2400)
        coordinator.observeRestInput(.available(at: returned - 360))
        let target = try #require(coordinator.pendingBreakTarget)
        let interaction = try #require(coordinator.beginRoundInteraction(target: target, at: returned))
        coordinator.observeRestInput(.returned(at: returned))
        if deliverReminder {
            await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: returned)
            #expect(!locker.isShowing)
        }
        scheduler.nextBreakAfter = { $0 + 2400 }
        coordinator.skipNextBreak(target: target, now: returned + 0.1)
        coordinator.finishRoundInteraction(interaction)
        await Task.yield()

        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(!locker.isShowing)
        let record = try #require(log.records.first)
        #expect(record.end == returned)
        #expect(record.recordedRange?.duration == 360)
        #expect(log.records.count == 1)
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
    func confirmationDoesNotRoundTheFirstInputUpToTheTarget(duration: TimeInterval) async throws {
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
        if qualifies { try #require(await waitUntil { coordinator.currentStatistics.breaksCompleted == 1 }) }

        #expect(coordinator.currentStatistics.breaksCompleted == (qualifies ? 1 : 0))
        #expect(coordinator.localStatus().nextBreakAt == (qualifies ? firstInput : start) + 2400)
        #expect(log.records.first?.end == (qualifies ? firstInput : nil))
    }

    @Test
    func uncertainHIDBoundaryCrossingTheTargetDoesNotSettleTheRound() {
        let start = Calendar.current.startOfDay(for: Date() + 86400) + 36000
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: true), now: start)
        coordinator.observeRestInput(.available(at: start))
        coordinator.observeRestInput(.estimatedReturn(earliest: start + 299.98, latest: start + 300.02))

        #expect(coordinator.localStatus(now: start + 301).nextBreakAt == start + 2400)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(log.records.first?.outcome == nil)
        #expect(log.records.first?.end == start + 300.02)
    }

    @Test
    func restInferenceAndDeskPresenceUseIndependentEvidence() {
        let start = Date()
        let (coordinator, _, _, log) = coordinatorWithInterval()
        defer { coordinator.stop() }
        coordinator.start(with: [], preferences: AppPreferences(), now: start)
        coordinator.observeRestInput(.available(at: start))
        #expect(coordinator.deskPresence(at: start) == .unknown)
        coordinator.observeRestInput(.returned(at: start))
        #expect(coordinator.deskPresence(at: start) == .present(at: start, evidence: .localInput))
        #expect(coordinator.deskPresence(at: start + 300) == .unknown)

        let returned = start + 420
        coordinator.observeRestInput(.returned(at: returned))
        #expect(log.records.first?.recordedRange?.duration == 420)
        #expect(log.records.first?.startEvidence == .inputEstimate)
        #expect(coordinator.deskPresence(at: returned) == .present(at: returned, evidence: .localInput))
        #expect(coordinator.deskPresence(at: returned + 60) == .unknown)
        #expect(log.records.count == 1)

        coordinator.observeRestInput(.unavailable(at: returned + 1))
        coordinator.observeRestInput(.returned(at: returned + 1))
        #expect(coordinator.deskPresence(at: returned + 2) == .unknown)

        coordinator.confirmDeskAbsence(at: returned + 2)
        #expect(coordinator.deskPresence(at: returned + 3) == .away(confirmedAt: returned + 2))
        coordinator.observeRestInput(.available(at: returned + 3))
        coordinator.observeRestInput(.returned(at: returned + 4))
        #expect(coordinator.deskPresence(at: returned + 4) == .present(at: returned + 4, evidence: .localInput))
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
        coordinator.handleSystemWake(now: interrupted + 120)
        coordinator.observeRestInput(.returned(at: interrupted + 130))
        #expect(coordinator.localStatus().nextBreakAt == nil)
        #expect(coordinator.currentStatistics.totalBreaks == 0)

        scheduler.nextBreakAfter = { $0 + 2400 }
        let unlocked = interrupted + 150
        coordinator.handleScreenUnlock(now: unlocked)
        #expect(coordinator.currentStatistics.breaksCompleted == (completed ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == (completed ? 0 : 1))
        let fullscreen = try #require(log.records.first { $0.observedFrom != nil })
        #expect(fullscreen.end == interrupted)
        #expect(fullscreen.endEvidence == .screenLocked)
        #expect(fullscreen.recordedRange != nil)
        let lock = try #require(log.records.first { $0.startEvidence == .screenLocked })
        #expect(lock.recordedRange == DateInterval(start: interrupted, end: unlocked))
        let returned = unlocked + 10
        coordinator.observeRestInput(.returned(at: returned))
        #expect(coordinator.localStatus().nextBreakAt == (completed ? returned : unlocked) + 2400)
        #expect(log.records.count == 2)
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

    @Test
    func aRelaunchKeepsTheKnownIdleCreditInStatistics() async throws {
        let start = Calendar.current.startOfDay(for: Date() + 86400) + 36000
        let due = start + 2400
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        let preferences = AppPreferences(idleDetectionEnabled: true)
        let (original, _, _, log) = coordinatorWithInterval()
        original.start(with: [schedule], preferences: preferences, statistics: BreakStatistics(date: start), now: start)
        original.observeRestInput(.available(at: due - 300))
        await original.scheduledBreakDue(at: due, context: .clear, processingAt: due)
        let state = try JSONDecoder().decode(EnforcementState.self, from: JSONEncoder().encode(original.captureEnforcementState()))
        let stats = original.currentStatistics
        original.stop()

        let (reopened, _, _, _) = coordinatorWithInterval()
        defer { reopened.stop() }
        var history = BreakHistory()
        history.recordDay(stats, hasActiveSchedule: true)
        reopened.onRestInterval = { history.recordInterval($0); log.records.append($0) }
        reopened.start(with: [schedule], preferences: preferences, statistics: stats, restoring: state, now: due + 60)

        #expect(history.aggregateStats(for: .today, referenceDate: due).totalCompleted == 1)
        #expect(history.aggregateStats(for: .today, referenceDate: due).recordedBreakTime == 300)
        #expect(log.records.first?.end == due)
        #expect(reopened.captureEnforcementState().waitingForRestReturn != nil)
        let timeline = StatisticsTimeline(history: history, period: .today, anchor: due,
                                          now: due + 60, calendar: .current)
        let inferred = timeline.days.flatMap(\.segments).filter { $0.kind == .inferredRest }
        #expect(inferred.map { $0.time.interval } == [DateInterval(start: due - 300, end: due)])

        reopened.observeRestInput(.available(at: due + 60))
        reopened.observeRestInput(.returned(at: due + 180))
        #expect(reopened.currentStatistics.breaksCompleted == 1)
        #expect(reopened.captureEnforcementState().waitingForRestReturn == nil)
        #expect(reopened.localStatus(now: due + 180).nextBreakAt == due + 2580)
        #expect(log.records.count == 1)
    }

    @Test
    func aPostponedBreakStartsItsNewRestAtTheSecondFullscreen() async throws {
        let (coordinator, scheduler, locker, log) = coordinatorWithInterval(deferralPollingInterval: 0.02)
        defer { coordinator.stop() }
        let due = Date() + 0.05
        scheduler.nextBreakAfter = nil
        scheduler.nextBreakTimeToReturn = due
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(postponeReturnDelay: 1, idleDetectionEnabled: false),
                          now: due - 2400)
        coordinator.observeRestInput(.available(at: due - 10))
        try #require(await waitUntil { locker.isShowing })
        coordinator.postponeActiveBreak(now: try #require(locker.lastShownAt) + 0.01)
        try #require(await waitUntil { locker.showCount == 2 })
        let reappeared = try #require(locker.lastShownAt)
        coordinator.completeActiveBreak(now: reappeared + 300)
        let record = try #require(log.records.last)
        #expect(log.records.count == 2)
        #expect(record.startEvidence == .fullscreen)
        #expect(record.start == record.observedFrom)
        let duration = try #require(record.recordedRange?.duration)
        #expect(abs(duration - 300) < 0.05)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
    }

    @Test
    func pomodoroKeepsFullIdleCreditDuringSharing() async throws {
        let detector = MockDetector()
        detector.contextToReturn = DetectionContext(screenSharingActive: true, idleDuration: 600)
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: detector, locker: MockLocker())
        defer { coordinator.stop() }
        coordinator.start(with: [], preferences: AppPreferences(screenSharingDetectionEnabled: true,
            screenSharingPostDeferral: .skipBreak, idleDetectionEnabled: true))
        coordinator.startPomodoro(PomodoroConfiguration(focus: 60, shortBreak: 60, longBreak: 60, rounds: 2),
                                  level: .gentle)
        coordinator.skipPomodoroPhase()
        try #require(await waitUntil {
            coordinator.pomodoroSession?.phase == .focus(round: 2) || coordinator.currentStatistics.breaksDeferred > 0
        })
        #expect(coordinator.pomodoroSession?.phase == .focus(round: 2))
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.currentStatistics.breaksDeferred == 0)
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

    @Test
    func sharingEndWaitsForTheOriginalPressedSkip() async throws {
        let start = Date()
        let scheduler = MockScheduler()
        scheduler.nextBreakAfter = { $0 + 2400 }
        let detector = MockDetector()
        detector.contextToReturn = DetectionContext(screenSharingActive: true)
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: detector, locker: locker,
                                           deferralPollingInterval: 0.02)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(screenSharingDetectionEnabled: true,
                              screenSharingPostDeferral: .skipBreak, idleDetectionEnabled: false), now: start)
        let round = try #require(coordinator.pendingBreakTarget)
        await coordinator.scheduledBreakDue(at: start + 2400, context: detector.contextToReturn, processingAt: start)
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: start + 0.1))
        detector.contextToReturn = .clear
        try await Task.sleep(for: .milliseconds(160))
        #expect(coordinator.pendingBreakTarget == round)
        coordinator.skipNextBreak(target: round, now: start + 1)
        coordinator.finishRoundInteraction(interaction)

        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        #expect(coordinator.pendingBreakTarget != round)
        #expect(!locker.isShowing)
    }

    @Test
    func postponeReturnWaitsForTheOriginalPressedSkip() async throws {
        let (coordinator, scheduler, locker, _) = coordinatorWithInterval(deferralPollingInterval: 0.02)
        defer { coordinator.stop() }
        var returnAt: Date?
        let countdown = Task {
            for await event in coordinator.events {
                if case .nextBreakScheduled(let date, deferralReason: .postponed) = event {
                    returnAt = date
                    return
                }
            }
        }
        defer { countdown.cancel() }
        let due = Date() + 0.05
        scheduler.nextBreakAfter = nil
        scheduler.nextBreakTimeToReturn = due
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(postponeReturnDelay: 0.1, idleDetectionEnabled: false),
                          now: due - 2400)
        try #require(await waitUntil { locker.isShowing })
        coordinator.postponeActiveBreak(now: try #require(locker.lastShownAt) + 0.01)
        let round = try #require(coordinator.pendingBreakTarget)
        let interaction = try #require(coordinator.beginRoundInteraction(target: round, at: Date()))
        try #require(await waitUntil { returnAt != nil })
        let deadline = try #require(returnAt)
        try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow) + 0.1))
        #expect(coordinator.pendingBreakTarget == round)
        scheduler.nextBreakAfter = { $0 + 2400 }
        coordinator.skipNextBreak(target: round)
        coordinator.finishRoundInteraction(interaction)

        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(locker.showCount == 1)
        #expect(!locker.isShowing)
    }

    private final class RestLog {
        var records: [RestInterval] = []
    }

    private func coordinatorWithInterval(deferralPollingInterval: TimeInterval = 10) -> (
        BreakCoordinator, MockScheduler, MockLocker, RestLog
    ) {
        let scheduler = MockScheduler()
        scheduler.nextBreakAfter = { $0 + 2400 }
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: locker,
                                           deferralPollingInterval: deferralPollingInterval)
        let log = RestLog()
        coordinator.onRestInterval = { log.records.append($0) }
        return (coordinator, scheduler, locker, log)
    }
}
