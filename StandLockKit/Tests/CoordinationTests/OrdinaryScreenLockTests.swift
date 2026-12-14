@testable import Coordination
@testable import Detection
import Foundation
import Scheduling
import StandLockCore
import Testing

@MainActor
struct OrdinaryScreenLockTests {
    @Test
    func longScreenLockCompletesTheManuallyPostponedBreak() async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let shown = try await fixture.showBreak()
        coordinator.postponeActiveBreak(now: shown)
        #expect(coordinator.localStatus().planState == .postponed)
        coordinator.observeRestInput(.available(at: shown))

        let locked = shown + 20 * 60
        let unlocked = locked + 112 * 60
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        try #require(await waitUntil { fixture.history.records.values.map(\.breaksCompleted).reduce(0, +) == 1 })
        #expect(fixture.history.records.values.map(\.breaksSkipped).reduce(0, +) == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == 0)
        #expect(fixture.locker.showCount == 1)
        #expect(fixture.recordedRest(from: shown, through: unlocked) == 132 * 60)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
        #expect(fixture.records.contains { $0.start == shown && $0.startEvidence == .inputEstimate })
    }

    @Test
    func postponingResetsTheOldFullscreenProgressForLockCredit() async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let shown = try await fixture.showBreak()
        let locked = shown + 120
        coordinator.postponeActiveBreak(now: locked)
        let unlocked = locked + 180
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        #expect(coordinator.currentStatistics.totalBreaks == 0)
        #expect(coordinator.localStatus(now: unlocked).planState == .postponed)
        #expect(fixture.recordedRest(from: shown, through: unlocked) == 300)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
    }

    @Test(arguments: [179.0, 180.0])
    func fullscreenAndScreenLockCombineAtTheOriginalTarget(lockedDuration: TimeInterval) async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let shown = try await fixture.showBreak()
        let originalAnchor = try #require(coordinator.localStatus(now: shown).continuousWorkStartedAt)
        let locked = shown + 120
        let unlocked = locked + lockedDuration
        coordinator.handleScreenLock(now: locked)
        #expect(!fixture.locker.isShowing)
        #expect(coordinator.currentStatistics.totalBreaks == 0)
        coordinator.handleScreenUnlock(now: unlocked)

        let completed = lockedDuration == 180
        #expect(coordinator.currentStatistics.breaksCompleted == (completed ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == (completed ? 0 : 1))
        #expect(fixture.recordedRest(from: shown, through: unlocked) == 120 + lockedDuration)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
        #expect(coordinator.localStatus(now: unlocked).nextBreakAt == (completed ? nil : unlocked + 2400))
        #expect(coordinator.localStatus(now: unlocked).continuousWorkStartedAt == (completed ? nil : originalAnchor))

        coordinator.observeRestInput(.available(at: unlocked))
        let returned = unlocked + 600
        coordinator.observeRestInput(.returned(at: returned))
        #expect(coordinator.localStatus(now: returned).nextBreakAt == (completed ? returned : unlocked) + 2400)
        #expect(coordinator.localStatus(now: returned).continuousWorkStartedAt == (completed ? returned : originalAnchor))
        #expect(fixture.locker.showCount == 1)
    }

    @Test(arguments: [false, true])
    func aCompletedFullscreenAndTheFollowingLockCountOneRound(explicitCompletion: Bool) async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let shown = try await fixture.showBreak()
        let locked = shown + 300
        let unlocked = locked + 7 * 60
        if explicitCompletion { coordinator.completeActiveBreak(now: locked) }
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(fixture.recordedRest(from: shown, through: unlocked) == 720)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
        #expect(coordinator.localStatus(now: unlocked).nextBreakAt == (explicitCompletion ? unlocked + 2400 : nil))
        coordinator.observeRestInput(.available(at: unlocked))
        let returned = unlocked + 10
        coordinator.observeRestInput(.returned(at: returned))
        #expect(coordinator.localStatus(now: returned).nextBreakAt == (explicitCompletion ? unlocked : returned) + 2400)
    }

    enum SleepAndLock: CaseIterable {
        case sleepOnly, sleepThenLockWakeFirst, lockDeliveredFirst, sleepThenLockUnlockFirst
        case unlockDeliveredBeforeLock, twoLocksDuringSleep, laterLockPairDeliveredFirst, lateLockPair
    }

    @Test(arguments: SleepAndLock.allCases)
    func sleepAndLockUseActualBoundariesAndWaitForBothReasons(scenario: SleepAndLock) async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let shown = try await fixture.showBreak()
        coordinator.observeRestInput(.available(at: shown))
        let slept = shown + 120
        let unlockDeliveredBeforeLock = scenario == .unlockDeliveredBeforeLock
        let locked = slept + (unlockDeliveredBeforeLock ? 100 : 60)
        let pairsDeliveredInReverse = scenario == .laterLockPairDeliveredFirst
        let split = scenario == .twoLocksDuringSleep || pairsDeliveredInReverse
        let firstUnlock = locked + 60
        let secondLock = firstUnlock + 30
        let lockDuration: TimeInterval = unlockDeliveredBeforeLock ? 200 : 180
        let unlocked = split ? secondLock + 120 : locked + lockDuration
        let wakeFirst = scenario == .sleepThenLockWakeFirst || scenario == .lockDeliveredFirst
        let woke = unlockDeliveredBeforeLock ? slept + 400 : unlocked + (wakeFirst ? -30 : 30)
        let closed = max(woke, unlocked)

        if scenario == .lockDeliveredFirst {
            coordinator.handleScreenLock(now: locked)
            coordinator.handleSystemSleep(now: slept)
        } else {
            coordinator.handleSystemSleep(now: slept)
        }
        #expect(!fixture.locker.isShowing)
        #expect(coordinator.currentStatistics.totalBreaks == 0)

        if scenario == .sleepOnly || scenario == .lateLockPair {
            coordinator.handleSystemWake(now: woke)
            #expect(coordinator.currentStatistics.breaksCompleted == 0)
            #expect(coordinator.currentStatistics.breaksSkipped == 1)
            #expect(fixture.recordedRest(from: shown, through: woke) == 120)
            #expect(coordinator.localStatus(now: woke).nextBreakAt == woke + 2400)
            if scenario == .lateLockPair {
                coordinator.handleScreenLock(now: locked)
                coordinator.handleScreenUnlock(now: unlocked)
                #expect(coordinator.currentStatistics.breaksCompleted == 0)
                #expect(coordinator.currentStatistics.breaksSkipped == 1)
                #expect(fixture.recordedRest(from: shown, through: woke) == 300)
                #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
                #expect(coordinator.localStatus(now: woke).nextBreakAt == woke + 2400)
            }
            return
        }

        if pairsDeliveredInReverse {
            coordinator.handleScreenLock(now: secondLock)
            coordinator.handleScreenUnlock(now: unlocked)
            coordinator.handleScreenLock(now: locked)
            coordinator.handleScreenUnlock(now: firstUnlock)
        } else {
            if unlockDeliveredBeforeLock { coordinator.handleScreenUnlock(now: unlocked) }
            if scenario != .lockDeliveredFirst { coordinator.handleScreenLock(now: locked) }
            coordinator.handleScreenLock(now: locked + 1)
            coordinator.handleSystemSleep(now: slept + 1)
            if split {
                coordinator.handleScreenUnlock(now: firstUnlock)
                #expect(coordinator.currentStatistics.totalBreaks == 0)
                #expect(coordinator.localStatus(now: firstUnlock).nextBreakAt == nil)
                coordinator.handleScreenLock(now: secondLock)
            }
        }
        if wakeFirst {
            coordinator.handleSystemWake(now: woke)
        } else if !unlockDeliveredBeforeLock, !pairsDeliveredInReverse {
            coordinator.handleScreenUnlock(now: unlocked)
        }
        coordinator.observeRestInput(.returned(at: min(unlocked, woke) + 2))
        #expect(coordinator.currentStatistics.totalBreaks == 0)
        #expect(coordinator.localStatus(now: min(unlocked, woke) + 2).nextBreakAt == nil)

        if wakeFirst {
            coordinator.handleScreenUnlock(now: unlocked)
        } else {
            coordinator.handleSystemWake(now: woke)
        }
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(fixture.recordedRest(from: shown, through: closed) == 120 + lockDuration)
        let lockRanges = split ? [DateInterval(start: locked, end: firstUnlock), DateInterval(start: secondLock, end: unlocked)]
            : [DateInterval(start: locked, end: unlocked)]
        #expect(fixture.lockRanges == lockRanges)
        #expect(coordinator.localStatus(now: closed).nextBreakAt == nil)

        let returned = closed + 10
        coordinator.observeRestInput(.returned(at: returned))
        #expect(coordinator.localStatus(now: returned).nextBreakAt == returned + 2400)
    }

    @Test(arguments: [59.0, 60.0], [false, true])
    func postponedBreakUsesTheExistingMinimumForInputCredit(quietDuration: TimeInterval,
                                                            usesIdleCredit: Bool) async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let postponed = fixture.startPostponed(usesIdleCredit: usesIdleCredit)
        coordinator.observeRestInput(.available(at: postponed))

        let locked = postponed + quietDuration
        let unlocked = postponed + 300
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)
        try #require(await waitUntil { !fixture.lockRanges.isEmpty })

        let completed = usesIdleCredit && quietDuration == 60
        #expect(coordinator.currentStatistics.breaksCompleted == (completed ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == (completed ? 0 : 1))
        #expect(fixture.recordedRest(from: postponed, through: unlocked) == 300)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
    }

    @Test(arguments: [false, true])
    func trustedInputAtTheLockBoundaryRefinesTheInferredHistory(arrivesBeforeSettlement: Bool) async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let postponed = fixture.startPostponed()
        coordinator.observeRestInput(.available(at: postponed))

        let locked = postponed + 150
        let unlocked = locked + 160
        coordinator.handleScreenLock(now: locked)
        if arrivesBeforeSettlement { coordinator.observeRestInput(.returned(at: locked)) }
        coordinator.handleScreenUnlock(now: unlocked)
        try #require(await waitUntil { !fixture.lockRanges.isEmpty })

        let completed = arrivesBeforeSettlement ? 0 : 1
        #expect(coordinator.currentStatistics.breaksCompleted == completed)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == 1 - completed)
        if !arrivesBeforeSettlement {
            #expect(fixture.recordedRest(from: postponed, through: unlocked) == 310)
            coordinator.observeRestInput(.candidate(at: locked, expiresAt: locked + 0.35))
            #expect(fixture.recordedRest(from: postponed, through: unlocked) == 310)
            coordinator.observeRestInput(.rejected(at: locked))
            #expect(fixture.recordedRest(from: postponed, through: unlocked) == 310)
            coordinator.observeRestInput(.returned(at: locked))
        }
        #expect(coordinator.currentStatistics.breaksCompleted == completed)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(fixture.recordedRest(from: postponed, through: unlocked) == 160)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
    }

    @Test(arguments: [false, true])
    func inputOccurredDuringLockCannotChangeThePreLockPrefix(deliveredBeforeLock: Bool) {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let quiet = fixture.startPostponed()
        let locked = quiet + 150
        let unlocked = locked + 160
        coordinator.observeRestInput(.available(at: quiet))
        if deliveredBeforeLock {
            coordinator.observeRestInput(.returned(at: locked + 0.125))
            coordinator.observeRestInput(.returned(at: locked + 0.25))
        }
        coordinator.handleScreenLock(now: locked)
        if !deliveredBeforeLock {
            coordinator.observeRestInput(.returned(at: locked + 0.125))
            coordinator.observeRestInput(.returned(at: locked + 0.25))
        }
        coordinator.handleScreenUnlock(now: unlocked)

        #expect(fixture.history.aggregateStats(for: .today, referenceDate: unlocked).totalCompleted == 1)
        #expect(fixture.recordedRest(from: quiet, through: unlocked) == 310)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == 0)
    }

    enum CandidateVerdict: CaseIterable {
        case confirmed, estimated, rejected, observationGap
    }

    @Test(arguments: CandidateVerdict.allCases, [false, true])
    func preLockInputVerdictsCanChangeTheRestAtUnlock(verdict: CandidateVerdict, candidateBeforeLock: Bool) async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let unlocked = Date()
        let locked = unlocked - 0.1875
        let postponed = locked - 299.875
        let inputAt = locked - 0.125
        fixture.startPostponed(at: postponed)
        coordinator.observeRestInput(.available(at: postponed))
        let candidate = RestInputEvent.candidate(at: inputAt, expiresAt: unlocked + 0.35)
        if candidateBeforeLock { coordinator.observeRestInput(candidate) }
        coordinator.handleScreenLock(now: locked)
        if !candidateBeforeLock { coordinator.observeRestInput(candidate) }
        coordinator.handleScreenUnlock(now: unlocked)
        #expect(coordinator.currentStatistics.totalBreaks == 0)
        let returned = unlocked + 0.0625
        if verdict == .rejected { coordinator.observeRestInput(.returned(at: returned)) }

        switch verdict {
        case .confirmed: coordinator.observeRestInput(.returned(at: inputAt))
        case .estimated: coordinator.observeRestInput(.estimatedReturn(earliest: inputAt - 0.0625, latest: inputAt))
        case .rejected: coordinator.observeRestInput(.rejected(at: inputAt))
        case .observationGap:
            coordinator.observeRestInput(.unavailable(at: inputAt - 0.0625))
            coordinator.observeRestInput(.available(at: inputAt))
            coordinator.observeRestInput(.rejected(at: inputAt))
        }

        try #require(await waitUntil {
            !fixture.lockRanges.isEmpty && !coordinator.hasPendingSystemInterruption
        })
        #expect(coordinator.currentStatistics.breaksCompleted == (verdict == .rejected ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == (verdict == .rejected ? 0 : 1))
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
        #expect(fixture.recordedRest(from: postponed, through: unlocked) == (verdict == .rejected ? 300.0625 : 0.3125))
        if verdict == .rejected {
            #expect(coordinator.localStatus(now: returned).nextBreakAt == returned + 2400)
        }
    }

    @Test
    func aShortLockWaitsForInputDeliveryAndThenForItsCandidateVerdict() async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let unlocked = Date()
        let locked = unlocked - 0.1875
        let postponed = locked - 299.875
        let inputAt = locked - 0.125
        fixture.startPostponed(at: postponed)
        coordinator.observeRestInput(.available(at: postponed))
        coordinator.observeRestInput(.candidate(at: inputAt, expiresAt: unlocked + 0.35))
        var boundaryFlushes = 0
        coordinator.onRestInputBoundary = { boundaryFlushes += 1 }

        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)
        #expect(coordinator.currentStatistics.totalBreaks == 0)
        #expect(fixture.recordedRest(from: postponed, through: unlocked) == 0.1875)
        boundaryFlushes = 0

        try #require(await waitUntil { fixture.recordedRest(from: postponed, through: unlocked) == 0.3125 })
        #expect((1...2).contains(boundaryFlushes))
        #expect(coordinator.currentStatistics.totalBreaks == 0)
        #expect(coordinator.localStatus(now: unlocked).planState == .postponed)
    }

    @Test
    func rejectingTheRecognizersEarlierReplacementClearsThePreLockCandidate() async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let unlocked = Date()
        let locked = unlocked - 0.1875
        let postponed = unlocked - 301
        let inputAt = locked - 0.125
        fixture.startPostponed(at: postponed)
        coordinator.observeRestInput(.available(at: postponed))
        var recognition = RestInputRecognition()
        for event in recognition.observe(earliest: inputAt, latest: inputAt, isIntentional: false) {
            coordinator.observeRestInput(event)
        }
        coordinator.handleScreenLock(now: locked)
        for event in recognition.observe(earliest: locked - 0.1875, latest: inputAt, isIntentional: false) {
            coordinator.observeRestInput(event)
        }
        coordinator.handleScreenUnlock(now: unlocked)
        #expect(coordinator.currentStatistics.totalBreaks == 0)

        for event in recognition.flush(at: unlocked + 1) { coordinator.observeRestInput(event) }
        try #require(await waitUntil { coordinator.currentStatistics.breaksCompleted == 1 })
        #expect(coordinator.localStatus(now: unlocked).postponeCount == 0)
        #expect(fixture.recordedRest(from: postponed, through: unlocked) == 301)
    }

    @Test
    func aSecondLockCanSettleThePostponedBreakWhileTheFirstAwaitsInputDelivery() {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let relocked = Date()
        let firstUnlock = relocked - 0.10
        let firstLock = firstUnlock - 0.05
        let postponed = firstLock - 5
        fixture.startPostponed(at: postponed)
        coordinator.observeRestInput(.available(at: postponed))
        coordinator.onRestInputBoundary = {}

        coordinator.handleScreenLock(now: firstLock)
        coordinator.handleScreenUnlock(now: firstUnlock)
        #expect(coordinator.currentStatistics.totalBreaks == 0)
        coordinator.handleScreenLock(now: relocked)
        let unlocked = relocked + 300
        coordinator.handleScreenUnlock(now: unlocked)

        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == 0)
        #expect(fixture.lockRanges == [DateInterval(start: firstLock, end: firstUnlock),
                                       DateInterval(start: relocked, end: unlocked)])
    }

    @Test(arguments: [300.0, 600.0])
    func aPostponedLongBreakKeepsItsOriginalTarget(lockDuration: TimeInterval) async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300, repetitionRule: RepetitionRule(
            shortBreakCount: 1, shortBreakDuration: 300, longBreakDuration: 600
        ))
        let postponed = fixture.startPostponed(schedule: schedule, repetitionIndex: 1)
        let unlocked = postponed + lockDuration
        coordinator.handleScreenLock(now: postponed)
        coordinator.handleScreenUnlock(now: unlocked)

        let completed = lockDuration == 600
        #expect(coordinator.currentStatistics.breaksCompleted == (completed ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == (completed ? 0 : 1))
        #expect(fixture.recordedRest(from: postponed, through: unlocked) == lockDuration)
    }

    @Test
    func completingByLockUsesTheDisplayedRoundsDailySlotAndAdvancesTheSeriesOnce() async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300, intervalCycle: [
            IntervalStep(duration: 2400), IntervalStep(duration: 1800)
        ], repetitionRule: RepetitionRule(shortBreakCount: 1, shortBreakDuration: 300, longBreakDuration: 600),
           dailyBreakCap: 1)
        let shown = try await fixture.showBreak(schedule: schedule)
        #expect(fixture.locker.lastDuration == 300)
        #expect(coordinator.captureEnforcementState().dailyBreakCounts[schedule.id] == 1)
        #expect(coordinator.captureEnforcementState().cycleIndices[schedule.id] == 1)

        let locked = shown + 120
        let unlocked = locked + 180
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenLock(now: locked + 1)
        coordinator.handleScreenUnlock(now: unlocked)
        coordinator.handleScreenUnlock(now: unlocked + 1)

        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        let state = coordinator.captureEnforcementState()
        #expect(state.dailyBreakCounts[schedule.id] == 1)
        #expect(state.cycleIndices[schedule.id] == 1)
        #expect(state.repetitionIndices[schedule.id] == 1)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
    }

    enum FixedWindowInterruption: CaseIterable {
        case shortLockInside, shortLockAcrossEnd, longLockAcrossEnd, sleepDeliveredFirst, lockDeliveredFirst
    }

    @Test(arguments: FixedWindowInterruption.allCases)
    func fixedWorkWindowControlsWhetherTheInterruptionKeepsThePostpone(scenario: FixedWindowInterruption) throws {
        let fixture = Fixture(scheduler: ScheduleEvaluator())
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        var schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        schedule.windows = [TimeWindow(startHour: 10, startMinute: 0, endHour: 12, endMinute: 0),
                            TimeWindow(startHour: 13, startMinute: 0, endHour: 15, endMinute: 0)]
        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        let mixed = scenario == .sleepDeliveredFirst || scenario == .lockDeliveredFirst
        let early = noon - 2 * 60
        let locked = mixed ? noon + 60 : early
        let lockedMinutes: TimeInterval = switch scenario {
        case .shortLockInside: 1
        case .shortLockAcrossEnd: 3
        case .longLockAcrossEnd: 10
        case .sleepDeliveredFirst, .lockDeliveredFirst: 5
        }
        let unlocked = locked + lockedMinutes * 60
        fixture.startPostponed(schedule: schedule, at: early - 60, windowEndsAt: noon)
        fixture.detector.contextToReturn = DetectionContext(cameraActive: true, microphoneActive: true)
        if scenario == .sleepDeliveredFirst { coordinator.handleSystemSleep(now: early) }
        coordinator.handleScreenLock(now: locked)
        if scenario == .lockDeliveredFirst { coordinator.handleSystemSleep(now: early) }
        coordinator.handleScreenUnlock(now: unlocked)
        if mixed {
            #expect(coordinator.currentStatistics.totalBreaks == 0)
            coordinator.handleSystemWake(now: unlocked + 1)
        }

        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
        #expect(coordinator.currentStatistics.breaksCompleted == (lockedMinutes >= 5 ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        coordinator.observeRestInput(.available(at: unlocked))
        let returned = unlocked + 5
        coordinator.observeRestInput(.returned(at: returned))
        if scenario == .shortLockInside {
            #expect(coordinator.localStatus(now: returned).planState == .postponed)
            #expect(coordinator.localStatus(now: returned).nextBreakAt == nil)
        } else {
            #expect(coordinator.localStatus(now: returned).postponeCount == 0)
            #expect(coordinator.localStatus(now: returned).nextBreakAt == noon + 100 * 60)
        }
        #expect(!fixture.locker.isShowing)
    }

    @Test(arguments: [false, true])
    func aLockInTheNextWorkWindowCannotCompleteTheExpiredPostponedBreak(windowEndWasCarried: Bool) throws {
        let fixture = Fixture(scheduler: ScheduleEvaluator())
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        var schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        schedule.windows = [TimeWindow(startHour: 10, startMinute: 0, endHour: 12, endMinute: 0),
                            TimeWindow(startHour: 13, startMinute: 0, endHour: 15, endMinute: 0)]
        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        fixture.startPostponed(schedule: schedule, at: noon - 10 * 60, windowEndsAt: windowEndWasCarried ? noon : nil)
        let locked = noon + 90 * 60
        let unlocked = locked + 480
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        #expect(coordinator.currentStatistics.totalBreaks == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == 0)
        #expect(coordinator.localStatus(now: unlocked).nextBreakAt == unlocked + 2400)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
    }

    @Test(arguments: [209.0, 300.0, 400.0])
    func pauseKeepsItsDeadlineAndCreditsOnlyLockTimeAfterIt(pausedSecondsOfLock: TimeInterval) throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let postponed = fixture.startPostponed()
        let locked = postponed + 5
        let deadline = locked + pausedSecondsOfLock
        let unlocked = locked + (pausedSecondsOfLock == 300 ? 600 : 300)
        coordinator.pause(until: deadline, now: postponed)
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        let completed = pausedSecondsOfLock == 300
        #expect(coordinator.currentStatistics.breaksCompleted == (completed ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == (completed ? 0 : 1))
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
        #expect(!fixture.locker.isShowing)
    }

    @Test(arguments: [false, true])
    func rebuildingDuringTheLockKeepsItsStartAndTheOldBreakTarget(changesTarget: Bool) throws {
        let fixture = Fixture()
        let original = fixture.coordinator
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        let locked = fixture.startPostponed(schedule: schedule)
        original.handleScreenLock(now: locked)

        let rebuilding = locked + 150
        var replacement = schedule
        if changesTarget { replacement.breakDuration = 600 }
        let coordinator = fixture.rebuild(with: [replacement], at: rebuilding)
        defer { coordinator.stop() }
        coordinator.handleScreenLock(now: rebuilding)
        #expect(coordinator.localStatus(now: rebuilding).nextBreakAt == nil)
        #expect(!fixture.locker.isShowing)

        let unlocked = locked + 300
        coordinator.handleScreenUnlock(now: unlocked)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == 0)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
    }

    @Test(arguments: [false, true])
    func rebuildingBeforeLockCarriesQuietOnlyAcrossContinuousObservation(hasPermissionGap: Bool) {
        let fixture = Fixture()
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        let postponed = fixture.startPostponed(schedule: schedule)
        let rebuilt = postponed + 130
        fixture.coordinator.observeRestInput(.available(at: postponed))
        if hasPermissionGap { fixture.coordinator.observeRestInput(.unavailable(at: rebuilt - 10)) }

        let coordinator = fixture.rebuild(with: [schedule], at: rebuilt)
        defer { coordinator.stop() }
        coordinator.observeRestInput(.available(at: rebuilt))
        let locked = postponed + 150
        let unlocked = locked + 160
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        #expect(coordinator.currentStatistics.breaksCompleted == (hasPermissionGap ? 0 : 1))
        #expect(coordinator.localStatus(now: unlocked).postponeCount == (hasPermissionGap ? 1 : 0))
        #expect(fixture.recordedRest(from: postponed, through: unlocked) == (hasPermissionGap ? 180 : 310))
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
    }

    @Test(arguments: [240.0, 360.0])
    func disablingTheCapturedScheduleStopsCreditAtTheChange(disablesAfter: TimeInterval) {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        var schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        let locked = fixture.startPostponed(schedule: schedule)
        coordinator.handleScreenLock(now: locked)
        schedule.isEnabled = false
        coordinator.replaceFixedSchedules([schedule], now: locked + disablesAfter)

        let unlocked = locked + 480
        coordinator.handleScreenUnlock(now: unlocked)
        #expect(coordinator.currentStatistics.breaksCompleted == (disablesAfter == 360 ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
        #expect(coordinator.localStatus(now: unlocked).postponeCount == 0)
        #expect(coordinator.localStatus(now: unlocked).nextBreakAt == nil)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
    }

    @Test
    func anEarnedCompletionWhileDisabledAdvancesTheSequenceOnReenable() async throws {
        let fixture = Fixture()
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300, repetitionRule: RepetitionRule(
            shortBreakCount: 1, shortBreakDuration: 300, longBreakDuration: 600
        ))
        let locked = fixture.startPostponed(schedule: schedule)
        fixture.coordinator.handleScreenLock(now: locked)

        let disabled = fixture.rebuild(with: [], at: locked + 360)
        let unlocked = locked + 480
        disabled.handleScreenUnlock(now: unlocked)
        #expect(disabled.currentStatistics.breaksCompleted == 1)

        let reenabled = unlocked + 10
        let coordinator = fixture.rebuild(with: [schedule], at: reenabled, from: disabled)
        defer { coordinator.stop() }
        let due = try #require(coordinator.localStatus(now: reenabled).nextBreakAt)
        await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: due)
        #expect(fixture.locker.isShowing)
        #expect(fixture.locker.lastDuration == 600)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
    }

    @Test(arguments: [4.0, 6.0])
    func crossingMidnightAttributesRestAndCompletionToTheirActualDays(minutesBeforeMidnight: TimeInterval) throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        var schedule = makeSchedule(breakInterval: 2400, breakDuration: 300, dailyBreakCap: 1)
        schedule.windows = [TimeWindow(startHour: 23, startMinute: 0, endHour: 1, endMinute: 0)]
        let midnight = Calendar.current.startOfDay(for: Date())
        let postponed = midnight - 10 * 60
        fixture.startPostponed(schedule: schedule, usesIdleCredit: false, at: postponed)
        coordinator.observeRestInput(.available(at: postponed))

        let locked = midnight - minutesBeforeMidnight * 60
        let unlocked = midnight + 4 * 60
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        let before = fixture.history.aggregateStats(for: .today, referenceDate: midnight - 1)
        let after = fixture.history.aggregateStats(for: .today, referenceDate: midnight + 1)
        #expect(before.recordedBreakTime == 10 * 60)
        #expect(after.recordedBreakTime == 4 * 60)
        #expect(before.totalCompleted == (minutesBeforeMidnight == 6 ? 1 : 0))
        #expect(after.totalCompleted == (minutesBeforeMidnight == 4 ? 1 : 0))
        #expect(coordinator.captureEnforcementState().dailyBreakCounts[schedule.id] == nil)
        #expect(coordinator.captureEnforcementState().cycleIndices[schedule.id] == nil)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
        #expect(fixture.records.contains { $0.start == postponed && $0.startEvidence == .inputEstimate })
    }

    @Test
    func aLockWithNoPendingRoundRecordsOnlyRestAndStillRequiresFlexibleWorkToStart() {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let locked = Date()
        let unlocked = locked + 300
        coordinator.start(with: [], preferences: AppPreferences(workScheduleMode: .flexible,
            flexibleWork: FlexibleWorkSettings(breakInterval: 2400, breakDuration: 300)), now: locked)
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        #expect(coordinator.currentStatistics.totalBreaks == 0)
        #expect(coordinator.isWaitingForWork)
        #expect(coordinator.localStatus(now: unlocked).nextBreakAt == nil)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])

        let workStarted = unlocked + 20
        coordinator.startWork(now: workStarted)
        #expect(coordinator.localStatus(now: workStarted).nextBreakAt == workStarted + 2400)
    }

    @Test
    func aLockWithinPomodoroKeepsItsExistingRestCredit() async throws {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let start = Date()
        coordinator.start(with: [], preferences: AppPreferences(), now: start)
        coordinator.startPomodoro(PomodoroConfiguration(focus: 60, shortBreak: 60, longBreak: 120, rounds: 2),
                                  level: .gentle, now: start)
        coordinator.skipPomodoroPhase()
        try #require(await waitUntil { fixture.locker.isShowing })
        let locked = try #require(fixture.locker.lastShownAt) + 1
        let unlocked = locked + 170
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)

        #expect(coordinator.pomodoroSession?.phase == .focus(round: 2))
        #expect(fixture.records.isEmpty)
        let statistics = fixture.history.aggregateStats(for: .today, referenceDate: unlocked)
        #expect(statistics.pomodoroEstimatedBreakTime == 60)
        #expect(statistics.totalBreakTime == 60)
    }

    @Test(arguments: [false, true])
    func aPomodoroSessionStartingDuringLockKeepsEarlierOrdinaryRest(endsDuringLock: Bool) {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let locked = Calendar.current.startOfDay(for: Date() - 86400) + 12 * 3600
        let quiet = locked - 100
        let sessionStart = locked + 100
        let sessionEnd = locked + 150
        let unlocked = locked + 170
        coordinator.start(with: [], preferences: AppPreferences(), now: quiet)
        coordinator.observeRestInput(.available(at: quiet))
        coordinator.handleScreenLock(now: locked)
        coordinator.startPomodoro(.standard, level: .gentle, now: sessionStart)
        if endsDuringLock { coordinator.stopPomodoro(now: sessionEnd) }
        coordinator.handleScreenUnlock(now: unlocked)

        let records = fixture.records.sorted { $0.start < $1.start }
        let laterRanges = endsDuringLock ? [DateInterval(start: sessionEnd, end: unlocked)] : []
        #expect(records.compactMap(\.recordedRange) == [DateInterval(start: quiet, end: locked),
                                                        DateInterval(start: locked, end: sessionStart)] + laterRanges)
        #expect(records.first?.startEvidence == .inputEstimate)
        #expect(records.first?.endEvidence == .screenLocked)
        #expect(fixture.recordedRest(from: locked, through: unlocked) == (endsDuringLock ? 220 : 200))
    }

    @Test(arguments: [false, true])
    func trustedReturnUsesOccurrenceTimeWhenUnlockNotificationIsDelayed(deliversReturnFirst: Bool) {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let locked = fixture.startPostponed(usesIdleCredit: false)
        let unlocked = locked + 300
        let returned = unlocked + 0.125
        coordinator.observeRestInput(.available(at: locked))
        coordinator.handleScreenLock(now: locked)
        if deliversReturnFirst { coordinator.observeRestInput(.returned(at: returned)) }
        coordinator.handleScreenUnlock(now: unlocked)
        if !deliversReturnFirst { coordinator.observeRestInput(.returned(at: returned)) }

        #expect(fixture.history.aggregateStats(for: .today, referenceDate: unlocked).totalCompleted == 1)
        #expect(coordinator.localStatus(now: returned).nextBreakAt == returned + 2400)
    }

    @Test
    func aLateObservedLockBeforeSleepUsesTheQuietBoundaryAtThatLock() {
        let fixture = Fixture()
        let coordinator = fixture.coordinator
        defer { coordinator.stop() }

        let quiet = fixture.startPostponed()
        let locked = quiet + 150
        let unlocked = locked + 160
        coordinator.observeRestInput(.available(at: quiet))
        coordinator.observeRestInput(.returned(at: locked + 0.125))
        coordinator.handleSystemSleep(now: locked + 0.25)
        coordinator.handleScreenLock(now: locked)
        coordinator.handleScreenUnlock(now: unlocked)
        coordinator.handleSystemWake(now: unlocked + 10)

        #expect(fixture.history.aggregateStats(for: .today, referenceDate: unlocked).totalCompleted == 1)
        #expect(fixture.recordedRest(from: quiet, through: unlocked) == 310)
    }

    @Test
    func interleavedLateLockPairsOnlySupplementHistory() async throws {
        let fixture = Fixture()
        let c = fixture.coordinator
        defer { c.stop() }
        let shown = try await fixture.showBreak()
        let slept = shown + 120
        let woke = slept + 600
        c.handleSystemSleep(now: slept)
        c.handleSystemWake(now: woke)
        let firstLock = slept + 10
        let firstUnlock = slept + 70
        let secondLock = slept + 200
        let secondUnlock = slept + 320
        c.handleScreenLock(now: firstLock)
        c.handleScreenLock(now: secondLock)
        c.handleScreenUnlock(now: firstUnlock)
        c.handleScreenUnlock(now: secondUnlock)
        let expected = [DateInterval(start: firstLock, end: firstUnlock), DateInterval(start: secondLock, end: secondUnlock)]
        #expect(fixture.lockRanges == expected)
        #expect(fixture.recordedRest(from: shown, through: woke) == 300)
        #expect(c.currentStatistics.breaksSkipped == 1)
        #expect(c.localStatus(now: woke).nextBreakAt == woke + 2400)
    }

    @Test
    func staleSleepReplayCannotStopTheResumedSchedule() async throws {
        let fixture = Fixture()
        let c = fixture.coordinator
        defer { c.stop() }
        let shown = try await fixture.showBreak()
        let slept = shown + 120
        let woke = slept + 40
        let unlocked = woke + 20
        c.handleSystemSleep(now: slept)
        c.handleScreenLock(now: slept + 10)
        c.handleSystemWake(now: woke)
        c.handleScreenUnlock(now: unlocked)
        #expect(c.localStatus(now: unlocked).nextBreakAt == unlocked + 2400)
        c.handleSystemSleep(now: slept)
        #expect(c.localStatus(now: unlocked + 1).nextBreakAt == unlocked + 2400)
        #expect(c.currentStatistics.breaksSkipped == 1)
    }

    @Test
    func lateLockCanPairWithAnUnlockSeenBeforeClosure() async throws {
        let fixture = Fixture()
        let c = fixture.coordinator
        defer { c.stop() }
        let shown = try await fixture.showBreak()
        let slept = shown + 120
        let woke = slept + 500
        let locked = slept + 60
        let unlocked = slept + 240
        c.handleSystemSleep(now: slept)
        c.handleScreenUnlock(now: unlocked)
        c.handleSystemWake(now: woke)
        c.handleScreenLock(now: locked)
        #expect(fixture.recordedRest(from: shown, through: woke) == 300)
        #expect(fixture.lockRanges == [DateInterval(start: locked, end: unlocked)])
        #expect(c.currentStatistics.breaksSkipped == 1)
        #expect(c.localStatus(now: woke).nextBreakAt == woke + 2400)
    }

    @Test(arguments: [false, true])
    func anAcceptedSkipWinsWhileUnlockAwaitsItsVerdict(candidateConfirmed: Bool) async throws {
        let fixture = Fixture()
        let c = fixture.coordinator
        defer { c.stop() }
        let unlocked = Date()
        let lock = unlocked - 0.1875
        let postponed = lock - 299.875
        let uncertain = lock - 0.125
        fixture.startPostponed(at: postponed)
        c.observeRestInput(.available(at: postponed))
        c.observeRestInput(.candidate(at: uncertain, expiresAt: unlocked + 0.35))
        c.handleScreenLock(now: lock)
        c.handleScreenUnlock(now: unlocked)
        let target = try #require(c.pendingBreakTarget)
        c.skipNextBreak(target: target, now: unlocked + 0.03)
        #expect(c.currentStatistics.breaksSkipped == 1)
        c.observeRestInput(candidateConfirmed ? .returned(at: uncertain) : .rejected(at: uncertain))
        try #require(await waitUntil { !c.hasPendingSystemInterruption })
        #expect(c.currentStatistics.breaksCompleted == 0)
        #expect(c.currentStatistics.breaksSkipped == 1)
        #expect(c.localStatus(now: unlocked + 1).planState != .postponed)
    }

    @Test
    func modeSwitchBeforeLockCannotCreditInvalidatedFullscreen() async throws {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let shown = try await f.showBreak()
        c.updatePreferences(AppPreferences(workScheduleMode: .flexible), now: shown + 60)
        c.handleScreenLock(now: shown + 90)
        c.handleScreenUnlock(now: shown + 390)
        #expect(c.currentStatistics.breaksCompleted == 0)
        #expect(c.currentStatistics.breaksSkipped == 0)
        #expect(c.isWaitingForWork)
    }

    @Test(arguments: [false, true])
    func firstReturnBetweenInterruptionsClearsTheOriginalWait(delayed: Bool) throws {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let firstUnlock = Date()
        let firstLock = firstUnlock - 0.05
        let postponed = firstLock - 305
        f.startPostponed(at: postponed)
        c.observeRestInput(.available(at: postponed))
        if delayed { c.onRestInputBoundary = {} }
        c.handleScreenLock(now: firstLock)
        c.handleScreenUnlock(now: firstUnlock)
        c.observeRestInput(.returned(at: firstUnlock + 0.01))
        c.handleScreenLock(now: firstUnlock + 0.1)
        let finalUnlock = firstUnlock + 601
        c.handleScreenUnlock(now: finalUnlock)
        #expect(c.currentStatistics.breaksCompleted == 1)
        #expect(c.currentStatistics.breaksSkipped == 0)
        #expect(c.localStatus(now: finalUnlock).nextBreakAt == finalUnlock + 2400)
    }

    @Test
    func postponingAfterTheDisplayWindowCannotBorrowTheNextWindow() async throws {
        let f = Fixture(scheduler: ScheduleEvaluator())
        let c = f.coordinator
        defer { c.stop() }
        let calendar = Calendar.current
        let minute = try #require(calendar.dateInterval(of: .minute, for: Date())?.start)
        func window(from: TimeInterval, to: TimeInterval) -> TimeWindow {
            let a = calendar.dateComponents([.hour, .minute], from: minute + from)
            let b = calendar.dateComponents([.hour, .minute], from: minute + to)
            return TimeWindow(startHour: a.hour!, startMinute: a.minute!,
                              endHour: b.hour!, endMinute: b.minute!)
        }
        var schedule = makeSchedule(breakInterval: 1, breakDuration: 300)
        schedule.windows = [window(from: -300, to: 120), window(from: 180, to: 1200)]
        let shown = try await f.showBreak(schedule: schedule)
        try #require(shown < minute + 120)
        c.postponeActiveBreak(now: minute + 130)
        c.handleScreenLock(now: minute + 200)
        c.handleScreenUnlock(now: minute + 500)
        #expect(c.currentStatistics.breaksCompleted == 0)
        #expect(c.currentStatistics.breaksSkipped == 0)
        #expect(c.localStatus(now: minute + 500).postponeCount == 0)
    }

    @Test
    func pomodoroEndsThePauseForSubsequentOrdinaryRest() async throws {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let now = Date()
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        c.start(with: [schedule], preferences: AppPreferences(waitForBreakReturn: true), now: now - 120)
        c.pause(until: now + 7200, now: now - 90)
        c.startPomodoro(.standard, level: .gentle, now: now - 60)
        #expect(c.pausedUntil == nil)
        c.stopPomodoro(now: now - 30)
        let due = try #require(c.localStatus(now: now).nextBreakAt)
        await c.scheduledBreakDue(at: due, context: .clear, processingAt: now)
        let shown = try #require(f.locker.lastShownAt)
        c.postponeActiveBreak(now: shown)
        #expect(c.localStatus(now: shown).planState == .postponed)
        c.handleScreenLock(now: shown + 1)
        c.handleScreenUnlock(now: shown + 301)
        #expect(f.lockRanges.count == 1)
        #expect(c.currentStatistics.breaksCompleted == 1)
        #expect(c.localStatus(now: shown + 301).postponeCount == 0)
    }

    @Test
    func startingPomodoroDuringLockRetiresOlderPostpone() throws {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let t = f.startPostponed(usesIdleCredit: false)
        c.handleScreenLock(now: t + 1)
        c.startPomodoro(.standard, level: .gentle, now: t + 3)
        c.handleScreenUnlock(now: t + 5)
        c.stopPomodoro(now: t + 7)
        #expect(c.currentStatistics.totalBreaks == 0)
        #expect(c.localStatus(now: t + 7).planState == .work)
        #expect(c.localStatus(now: t + 7).postponeCount == 0)
    }

    @Test
    func startingPomodoroDuringVerdictRetiresOlderPostpone() async throws {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let unlocked = Date()
        let locked = unlocked - 0.0625
        let postponed = locked - 90
        f.startPostponed(at: postponed)
        c.observeRestInput(.available(at: postponed))
        let input = locked - 0.125
        c.observeRestInput(.candidate(at: input, expiresAt: input + RestInputRecognition.confirmationWindow))
        c.handleScreenLock(now: locked)
        c.handleScreenUnlock(now: unlocked)
        #expect(c.hasPendingSystemInterruption)
        c.startPomodoro(.standard, level: .gentle, now: unlocked + 0.05)
        c.observeRestInput(.rejected(at: input))
        try #require(await waitUntil { !c.hasPendingSystemInterruption })
        #expect(c.pomodoroSession != nil)
        c.stopPomodoro(now: unlocked + 30)
        #expect(c.localStatus(now: unlocked + 30).planState == .work)
        #expect(c.localStatus(now: unlocked + 30).postponeCount == 0)
    }

    @Test(arguments: [false, true])
    func lateDuplicateAndOutOfOrderBoundariesReconcileLockHistory(duplicateOnly: Bool) async throws {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let shown = try await f.showBreak()
        let slept = shown + 120
        let woke = slept + 600
        c.handleSystemSleep(now: slept)
        c.handleSystemWake(now: woke)
        c.handleScreenLock(now: slept + 10)
        if duplicateOnly {
            c.handleScreenLock(now: slept + 11)
            c.handleScreenUnlock(now: slept + 70)
            #expect(f.lockRanges.map(\.duration) == [60])
            #expect(f.recordedRest(from: shown, through: woke) == 180)
        } else {
            c.handleScreenUnlock(now: slept + 320)
            c.handleScreenUnlock(now: slept + 70)
            c.handleScreenLock(now: slept + 200)
            #expect(f.lockRanges.map(\.duration) == [60, 120])
            #expect(f.recordedRest(from: shown, through: woke) == 300)
        }
        #expect(c.currentStatistics.breaksSkipped == 1)
        #expect(c.localStatus(now: woke).nextBreakAt == woke + 2400)
    }

    @Test
    func trustedInputAtAnEarlierReorderedLockCutsOffInferredRest() {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let quiet = f.startPostponed()
        let locked = quiet + 150
        let unlocked = locked + 160
        c.observeRestInput(.available(at: quiet))
        c.observeRestInput(.returned(at: locked + 0.125))
        c.handleSystemSleep(now: locked + 0.25)
        c.observeRestInput(.returned(at: locked))
        c.handleScreenLock(now: locked)
        c.handleScreenUnlock(now: unlocked)
        c.handleSystemWake(now: unlocked + 10)
        #expect(f.history.aggregateStats(for: .today, referenceDate: unlocked).totalCompleted == 0)
        #expect(f.recordedRest(from: quiet, through: unlocked) == 160)
    }

    @Test(arguments: [false, true])
    func observationGapAppliesWhenTheEarlierLockArrivesLater(restoredBeforeLock: Bool) {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let quiet = f.startPostponed()
        let locked = quiet + 150
        let unlocked = locked + 160
        c.observeRestInput(.available(at: quiet))
        c.observeRestInput(.returned(at: locked + 0.125))
        c.handleSystemSleep(now: locked + 0.25)
        c.observeRestInput(.unavailable(at: locked - 0.125))
        if restoredBeforeLock { c.observeRestInput(.available(at: locked - 0.0625)) }
        c.handleScreenLock(now: locked)
        c.handleScreenUnlock(now: unlocked)
        c.handleSystemWake(now: unlocked + 10)
        let recorded = f.recordedRest(from: quiet, through: unlocked)
        #expect(recorded == (restoredBeforeLock ? 160.0625 : 160))
        #expect(f.history.aggregateStats(for: .today, referenceDate: unlocked).totalCompleted == 0)
    }

    @Test
    func aLateEarlierLockStartPreservesManualExclusion() throws {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let slept = f.startPostponed(usesIdleCredit: false)
        let woke = slept + 600
        c.handleSystemSleep(now: slept)
        c.handleScreenLock(now: slept + 11)
        c.handleScreenUnlock(now: slept + 70)
        c.handleSystemWake(now: woke)
        let original = try #require(f.records.first { $0.startEvidence == .screenLocked })
        let excluded = f.history.correctInterval(id: original.id, with: .excluded, now: woke)
        #expect(excluded)
        #expect(f.recordedRest(from: slept, through: woke) == 0)
        c.handleScreenLock(now: slept + 10)
        let details = f.history.restIntervals(for: .today, referenceDate: woke)
            .filter { $0.startEvidence == .screenLocked }
        #expect(details.map(\.id) == [original.id])
        #expect(f.recordedRest(from: slept, through: woke) == 0)
    }

    @Test(arguments: [false, true])
    func trustedInputBeforeSleepIsReplayedByOccurrenceAtLock(earliestFirst: Bool) {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let quiet = f.startPostponed()
        let locked = quiet + 150
        let unlocked = locked + 160
        c.observeRestInput(.available(at: quiet))
        let deliveries = earliestFirst ? [locked, locked + 0.125] : [locked + 0.125, locked]
        for at in deliveries { c.observeRestInput(.returned(at: at)) }
        c.handleSystemSleep(now: locked + 0.25)
        c.handleScreenLock(now: locked)
        c.handleScreenUnlock(now: unlocked)
        c.handleSystemWake(now: unlocked + 10)
        #expect(f.recordedRest(from: quiet, through: unlocked) == 160)
        #expect(f.history.aggregateStats(for: .today, referenceDate: unlocked).totalCompleted == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func aLateEarlierLockCannotTakeAnIndependentLocksCorrection(earlierUnlockFirst: Bool, useBounds: Bool) throws {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let slept = f.startPostponed(usesIdleCredit: false)
        let woke = slept + 600
        c.handleSystemSleep(now: slept)
        c.handleScreenLock(now: slept + 200)
        c.handleScreenUnlock(now: slept + 320)
        c.handleSystemWake(now: woke)
        let corrected = try #require(f.records.first { $0.startEvidence == .screenLocked })
        let correction: RestInterval.Correction = useBounds ? .bounds(start: slept + 215, end: slept + 300) : .excluded
        let saved = f.history.correctInterval(id: corrected.id, with: correction, now: woke)
        #expect(saved)
        if earlierUnlockFirst {
            c.handleScreenUnlock(now: slept + 70)
            c.handleScreenLock(now: slept + 10)
        } else {
            c.handleScreenLock(now: slept + 10)
            c.handleScreenUnlock(now: slept + 70)
        }
        c.handleScreenLock(now: slept + 200)
        c.handleScreenUnlock(now: slept + 320)
        c.handleScreenLock(now: slept + 10)
        c.handleScreenUnlock(now: slept + 70)
        let credit = f.recordedRest(from: slept, through: woke)
        #expect(credit == (useBounds ? 145 : 60))
        let original = try #require(f.history.restIntervals(for: .today, referenceDate: woke).first { $0.id == corrected.id })
        let start = original.start.timeIntervalSince(slept)
        let end = original.end.timeIntervalSince(slept)
        #expect(start == 200 && end == 320)
    }

    @Test(arguments: [0, 1, 2, 3, 4, 5])
    func reorderedCoverageAndSystemEventsRetainProvenQuietTime(order: Int) {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let quiet = f.startPostponed()
        let locked = quiet + 150
        let unlocked = locked + 160
        c.observeRestInput(.available(at: quiet))
        let gap = { c.observeRestInput(.unavailable(at: locked - 0.25)) }
        let repair = { c.observeRestInput(.available(at: locked - 0.0625)) }
        let sleep = { c.handleSystemSleep(now: locked + 0.25) }
        let lock = { c.handleScreenLock(now: locked) }
        switch order {
        case 0: gap(); repair(); sleep(); lock()
        case 1: gap(); sleep(); repair(); lock()
        case 2: gap(); sleep(); lock(); repair()
        case 3: sleep(); gap(); repair(); lock()
        case 4: lock(); gap(); repair(); sleep()
        default: gap(); repair(); lock(); sleep()
        }
        c.handleScreenUnlock(now: unlocked)
        c.handleSystemWake(now: unlocked + 10)
        let credit = f.recordedRest(from: quiet, through: unlocked)
        #expect(credit == 160.0625)
        #expect(f.history.aggregateStats(for: .today, referenceDate: unlocked).totalCompleted == 0)
    }

    @Test(arguments: [false, true])
    func trustedInputAtTheLockSurvivesAMonitoringGapDuringSleep(inputBeforeDelayedLock: Bool) {
        let f = Fixture()
        let c = f.coordinator
        defer { c.stop() }
        let quiet = f.startPostponed()
        let locked = quiet + 150
        let unlocked = locked + 160
        c.observeRestInput(.available(at: quiet))
        c.observeRestInput(.unavailable(at: locked + 0.125))
        c.handleSystemSleep(now: locked + 0.25)
        c.observeRestInput(.available(at: locked + 0.375))
        if inputBeforeDelayedLock { c.observeRestInput(.returned(at: locked)) }
        c.handleScreenLock(now: locked)
        if !inputBeforeDelayedLock { c.observeRestInput(.returned(at: locked)) }
        c.handleScreenUnlock(now: unlocked)
        c.handleSystemWake(now: unlocked + 10)
        let credit = f.recordedRest(from: quiet, through: unlocked)
        let completed = f.history.aggregateStats(for: .today, referenceDate: unlocked).totalCompleted
        #expect(credit == 160)
        #expect(completed == 0)
    }

    @MainActor
    private final class Fixture {
        let scheduler: SchedulingEngine
        let detector = MockDetector()
        let locker = MockLocker()
        let coordinator: BreakCoordinator
        var history = BreakHistory()

        init(scheduler: SchedulingEngine? = nil) {
            let defaultScheduler = MockScheduler()
            defaultScheduler.nextBreakAfter = { $0 + 2400 }
            self.scheduler = scheduler ?? defaultScheduler
            coordinator = BreakCoordinator(scheduler: self.scheduler, detector: detector, locker: locker,
                                           deferralPollingInterval: 10)
            useHistory(for: coordinator)
        }

        func useHistory(for coordinator: BreakCoordinator) {
            coordinator.onRestInterval = { [weak self] in self?.history.recordInterval($0) }
            coordinator.onStatisticsUpdated = { [weak self] in self?.history.recordDay($0, hasActiveSchedule: true) }
            coordinator.onPriorDayCompletion = { [weak self] in self?.history.recordPriorDayCompletion(roundID: $0, on: $1) }
            coordinator.onPriorDaySkip = { [weak self] in self?.history.recordPriorDaySkip(roundID: $0, on: $1) }
        }

        func rebuild(with schedules: [Schedule], at date: Date, from original: BreakCoordinator? = nil) -> BreakCoordinator {
            let coordinator = original ?? self.coordinator
            let state = coordinator.captureEnforcementState()
            let statistics = coordinator.currentStatistics
            coordinator.stop(now: date)
            let replacement = BreakCoordinator(scheduler: scheduler, detector: detector, locker: locker,
                                               deferralPollingInterval: 10)
            useHistory(for: replacement)
            replacement.start(with: schedules, preferences: AppPreferences(waitForBreakReturn: true),
                              statistics: statistics, restoring: state, now: date)
            return replacement
        }

        var records: [RestInterval] { history.timelineRestIntervals }

        var lockRanges: [DateInterval] {
            records.filter { $0.startEvidence == .screenLocked && $0.endEvidence == .screenUnlocked }
                .compactMap(\.recordedRange).sorted { $0.start < $1.start }
        }

        func recordedRest(from start: Date, through end: Date) -> TimeInterval {
            let firstDay = Calendar.current.startOfDay(for: start)
            let lastDay = Calendar.current.startOfDay(for: end)
            let days = Calendar.current.dateComponents([.day], from: firstDay, to: lastDay).day ?? 0
            return (0...days).compactMap { Calendar.current.date(byAdding: .day, value: $0, to: firstDay) }.reduce(0) {
                $0 + history.aggregateStats(for: .today, referenceDate: $1).recordedBreakTime
            }
        }

        func showBreak(schedule: Schedule = makeSchedule(breakInterval: 2400, breakDuration: 300),
                       preferences: AppPreferences = AppPreferences(waitForBreakReturn: true)) async throws -> Date {
            let start = Date()
            coordinator.start(with: [schedule], preferences: preferences,
                              statistics: BreakStatistics(date: start), now: start)
            let due = try #require(coordinator.localStatus(now: start).nextBreakAt)
            await coordinator.scheduledBreakDue(at: due, context: .clear, processingAt: start)
            try #require(locker.isShowing)
            var events = coordinator.events.makeAsyncIterator()
            while let event = await events.next() {
                if case .breakStarted(let started) = event { return started.scheduledAt }
            }
            throw CancellationError()
        }

        @discardableResult
        func startPostponed(schedule: Schedule = makeSchedule(breakInterval: 2400, breakDuration: 300),
                            usesIdleCredit: Bool = true, repetitionIndex: Int = 0, at date: Date? = nil,
                            windowEndsAt: Date? = nil) -> Date {
            let postponed = date ?? Calendar.current.startOfDay(for: Date() - 86400) + 12 * 3600
            var state = EnforcementState(dailyBreakCounts: [schedule.id: 1], cycleIndices: [schedule.id: 1],
                                         repetitionIndices: [schedule.id: repetitionIndex], postponedScheduleID: schedule.id,
                                         postponedScheduleCount: 1, postponedScheduleSlot: postponed)
            state.postponedAt = postponed
            state.postponedWindowEnd = windowEndsAt
            coordinator.start(with: [schedule],
                              preferences: AppPreferences(idleDetectionEnabled: usesIdleCredit, waitForBreakReturn: true),
                              statistics: BreakStatistics(date: postponed), restoring: state, now: postponed)
            return postponed
        }
    }
}
