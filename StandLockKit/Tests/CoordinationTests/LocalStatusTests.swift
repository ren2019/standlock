import Foundation
import Testing
import Coordination
import StandLockCore

@MainActor
@Suite("Local status file")
struct LocalStatusTests {
    @Test(arguments: [0.0, 240.0])
    func continuousWorkAnchorSurvivesAnActiveSkipInPublishedSnapshot(partialRestSeconds: TimeInterval) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("status.json")
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let scheduler = MockScheduler()
        scheduler.nextBreakTimeToReturn = Date().addingTimeInterval(0.1)
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: locker)
        var emittedIntervals: [RestInterval] = []
        coordinator.onRestInterval = { emittedIntervals.append($0) }
        let publisher = LocalStatusPublisher(directory: directory, notificationName: .init(UUID().uuidString)) {
            let now = Date()
            let plan = coordinator.localStatus(now: now)
            return LocalStatusSnapshot(
                updatedAt: now, planState: plan.planState, nextBreakAt: plan.nextBreakAt,
                postponeCount: plan.postponeCount, inputIdleSeconds: nil,
                continuousWorkStartedAt: plan.continuousWorkStartedAt
            )
        }
        defer {
            publisher.stop()
            coordinator.stop()
        }

        coordinator.start(with: [makeSchedule(breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: false), now: start)
        publisher.start()
        try #require(await waitUntil { locker.isShowing })
        let shownAt = try #require(locker.lastShownAt)
        scheduler.nextBreakTimeToReturn = Date().addingTimeInterval(600)
        coordinator.skipActiveBreak(now: shownAt + partialRestSeconds)
        publisher.refreshForPlanChange()

        let exported = try readStatus(file)
        #expect(exported["planState"] as? String == "work")
        #expect(exported["continuousWorkStartedAt"] as? String == ISO8601DateFormatter().string(from: start))
        #expect(coordinator.currentStatistics.breaksSkipped == 1)
        #expect(coordinator.currentStatistics.breaksCompleted == 0)
        let interval = try #require(emittedIntervals.first)
        #expect(emittedIntervals.count == 1)
        #expect(interval.outcome == .skipped)
        if partialRestSeconds == 0 {
            #expect(interval.recordedRange == nil)
        } else {
            let duration = try #require(interval.recordedRange?.duration)
            #expect(abs(duration - 240) < 0.001)
        }
    }

    @Test(arguments: [LocalStatusSnapshot.PlanState.paused, .deferred])
    func pausedAndDeferredStatesKeepTheContinuousWorkAnchor(expectedState: LocalStatusSnapshot.PlanState) async throws {
        let start = Date()
        let scheduler = MockScheduler()
        scheduler.nextBreakTimeToReturn = start + (expectedState == .paused ? 2400 : 0.05)
        let detector = MockDetector()
        detector.contextToReturn = DetectionContext(cameraActive: true)
        let coordinator = BreakCoordinator(
            scheduler: scheduler, detector: detector, locker: MockLocker(), deferralPollingInterval: 0.05
        )
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(cameraDetection: .deferBreak, idleDetectionEnabled: false), now: start)

        if expectedState == .paused {
            coordinator.pause(for: 600, now: start)
        } else {
            try #require(await waitUntil { coordinator.localStatus().planState == .deferred })
        }

        let status = coordinator.localStatus()
        #expect(status.planState == expectedState)
        #expect(status.continuousWorkStartedAt == start)
    }

    private enum UncompletedExit: CaseIterable {
        case menu, postponed, escape
    }

    @Test(arguments: UncompletedExit.allCases)
    private func uncompletedExitsKeepTheContinuousWorkAnchor(exit: UncompletedExit) async throws {
        let start = Date()
        let scheduler = MockScheduler()
        scheduler.nextBreakTimeToReturn = Date().addingTimeInterval(0.1)
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: locker)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: false), now: start)
        scheduler.nextBreakAfter = { $0 + 2400 }

        switch exit {
        case .menu:
            coordinator.skipNextBreak(now: start + 60)
            coordinator.skipNextBreak(now: start + 120)
        case .postponed:
            try #require(await waitUntil { locker.isShowing })
            coordinator.postponeActiveBreak(now: try #require(locker.lastShownAt))
            coordinator.skipNextBreak(now: start + 60)
        case .escape:
            try #require(await waitUntil { locker.isShowing })
            coordinator.escapeActiveBreak(now: try #require(locker.lastShownAt) + 240)
        }

        let status = coordinator.localStatus(now: start + 180)
        #expect(status.planState == .work)
        #expect(status.continuousWorkStartedAt == start)
        #expect(coordinator.currentStatistics.breaksSkipped == (exit == .menu ? 2 : exit == .postponed ? 1 : 0))
        #expect(coordinator.currentStatistics.breaksEscaped == (exit == .escape ? 1 : 0))
    }

    @Test
    func completedRestStartsANewContinuousWorkAnchor() async throws {
        let start = Date()
        let scheduler = MockScheduler()
        scheduler.nextBreakTimeToReturn = Date().addingTimeInterval(0.1)
        let locker = MockLocker()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: locker)
        defer { coordinator.stop() }
        coordinator.start(with: [makeSchedule(breakInterval: 2400, breakDuration: 300)],
                          preferences: AppPreferences(idleDetectionEnabled: false), now: start)
        try #require(await waitUntil { locker.isShowing })
        let completedAt = try #require(locker.lastShownAt) + 300
        scheduler.nextBreakAfter = { $0 + 2400 }

        coordinator.completeActiveBreak(now: completedAt)

        let status = coordinator.localStatus(now: completedAt)
        #expect(status.planState == .work)
        #expect(status.continuousWorkStartedAt == completedAt)
        #expect(coordinator.currentStatistics.breaksCompleted == 1)
        #expect(coordinator.currentStatistics.breaksSkipped == 0)
    }

    @Test
    func continuousWorkAnchorSurvivesCoordinatorRebuildAndDayRollover() throws {
        let start = Calendar.current.startOfDay(for: Date()) + 12 * 3600
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        let scheduler = MockScheduler()
        scheduler.nextBreakAfter = { $0 + 2400 }
        let original = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: MockLocker())
        original.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: false),
                       statistics: BreakStatistics(date: start), now: start)
        original.skipNextBreak(now: start + 600)
        let statistics = original.currentStatistics
        let state = try JSONDecoder().decode(EnforcementState.self,
            from: JSONEncoder().encode(original.captureEnforcementState()))
        original.stop(now: start + 601)

        let reopened = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: MockLocker())
        defer { reopened.stop() }
        reopened.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: false),
                       statistics: statistics, restoring: state, now: start + 3600)
        #expect(reopened.localStatus(now: start + 3600).continuousWorkStartedAt == start)

        reopened.refreshDailyRollover(now: start + 86_400)
        #expect(reopened.localStatus(now: start + 86_400).continuousWorkStartedAt == start)
    }

    @Test
    func stateSavedBeforeTheAnchorUsesPendingRoundForBestEffortLegacyMigration() throws {
        let start = Date()
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        let saved = EnforcementState(pendingBreakDates: [schedule.id: start + 2400])
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        json.removeValue(forKey: "continuousWorkStartedAt")
        let state = try JSONDecoder().decode(EnforcementState.self,
            from: JSONSerialization.data(withJSONObject: json))
        let scheduler = MockScheduler()
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: MockLocker())
        defer { coordinator.stop() }

        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: false),
                          statistics: BreakStatistics(date: start), restoring: state, now: start + 600)

        #expect(coordinator.localStatus(now: start + 600).continuousWorkStartedAt == start)
    }

    @Test
    func explicitNullAnchorDoesNotRunLegacyMigrationAfterRoundTrip() throws {
        let start = Date()
        let schedule = makeSchedule(breakInterval: 2400, breakDuration: 300)
        let saved = EnforcementState(
            pendingBreakDates: [schedule.id: start + 2400], continuousWorkStartedAt: nil
        )
        let data = try JSONEncoder().encode(saved)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["continuousWorkStartedAt"] is NSNull)
        let state = try JSONDecoder().decode(EnforcementState.self, from: data)
        let coordinator = BreakCoordinator(scheduler: MockScheduler(), detector: MockDetector(), locker: MockLocker())
        defer { coordinator.stop() }

        coordinator.start(with: [schedule], preferences: AppPreferences(idleDetectionEnabled: false),
                          statistics: BreakStatistics(date: start), restoring: state, now: start + 600)

        #expect(coordinator.localStatus(now: start + 600).continuousWorkStartedAt == start + 600)
    }

    @Test
    func completedRestOnAnotherScheduleDoesNotRestoreADormantAnchor() async throws {
        let start = Date()
        let disabledAt = start + 600
        let completedAt = start + 600
        let restartedAt = completedAt + 60
        let pendingBreakA = start + 5400
        let scheduleA = makeSchedule(breakInterval: 5400, breakDuration: 300)
        let scheduleB = makeSchedule(breakInterval: 2400, breakDuration: 300, dailyBreakCap: 1)
        let scheduler = MockScheduler()
        scheduler.nextBreakTimes = [scheduleA.id: pendingBreakA, scheduleB.id: Date().addingTimeInterval(0.1)]
        let preferences = AppPreferences(idleDetectionEnabled: false)
        let original = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: MockLocker())
        defer { original.stop() }
        original.start(with: [scheduleA], preferences: preferences,
                       statistics: BreakStatistics(date: start), now: start)
        #expect(original.localStatus(now: start).continuousWorkStartedAt == start)
        let disabledState = original.captureEnforcementState()
        original.stop(now: disabledAt)

        let locker = MockLocker()
        let withoutA = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: locker)
        defer { withoutA.stop() }
        withoutA.start(with: [scheduleB], preferences: preferences,
                       statistics: BreakStatistics(date: start), restoring: disabledState, now: disabledAt)
        try #require(await waitUntil { locker.isShowing })
        withoutA.completeActiveBreak(now: completedAt)
        #expect(withoutA.localStatus(now: completedAt).continuousWorkStartedAt == nil)
        let completedState = try JSONDecoder().decode(EnforcementState.self,
            from: JSONEncoder().encode(withoutA.captureEnforcementState()))
        withoutA.stop(now: completedAt)

        let reopened = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: MockLocker())
        defer { reopened.stop() }
        reopened.start(with: [scheduleA, scheduleB], preferences: preferences,
                       statistics: BreakStatistics(date: start), restoring: completedState, now: restartedAt)

        let status = reopened.localStatus(now: restartedAt)
        #expect(status.nextBreakAt == pendingBreakA)
        #expect(status.continuousWorkStartedAt == restartedAt)
    }

    @Test
    func inactiveStatesDoNotPublishTheStoredAnchor() {
        let start = Date()
        let scheduler = MockScheduler()
        scheduler.nextBreakTimeToReturn = start + 2400
        let coordinator = BreakCoordinator(scheduler: scheduler, detector: MockDetector(), locker: MockLocker())
        coordinator.start(with: [makeSchedule(breakInterval: 2400)], preferences: AppPreferences(), now: start)
        #expect(coordinator.localStatus(now: start).continuousWorkStartedAt == start)

        coordinator.startPomodoro(.standard, level: .gentle, now: start + 60)
        #expect(coordinator.localStatus(now: start + 60).planState == .inactive)
        #expect(coordinator.localStatus(now: start + 60).continuousWorkStartedAt == nil)

        coordinator.stop(now: start + 120)
        #expect(coordinator.localStatus(now: start + 120).continuousWorkStartedAt == nil)
    }

    @Test
    func staysPostponedWhileReturnTimeAppearsAndDisappears() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("status.json")
        let scheduler = MockScheduler()
        scheduler.nextBreakTimeToReturn = Date().addingTimeInterval(0.05)
        let detector = MockDetector()
        detector.contextToReturn = DetectionContext(cameraActive: true)
        let coordinator = BreakCoordinator(
            scheduler: scheduler, detector: detector, locker: MockLocker(), deferralPollingInterval: 0.05
        )
        let publisher = LocalStatusPublisher(directory: directory, notificationName: .init(UUID().uuidString)) {
            let now = Date()
            let plan = coordinator.localStatus(now: now)
            return LocalStatusSnapshot(
                updatedAt: now, planState: plan.planState, nextBreakAt: plan.nextBreakAt,
                postponeCount: plan.postponeCount, inputIdleSeconds: nil,
                continuousWorkStartedAt: plan.continuousWorkStartedAt
            )
        }
        let listener = Task {
            for await _ in coordinator.events { publisher.refreshForPlanChange() }
        }
        defer {
            listener.cancel()
            publisher.stop()
            coordinator.stop()
        }

        func status() -> [String: Any] { (try? readStatus(file)) ?? [:] }

        coordinator.start(with: [makeSchedule()], preferences: AppPreferences(
            cameraDetection: .deferBreak, postponeReturnDelay: 30, idleDetectionEnabled: false
        ))
        publisher.start()
        #expect(await waitUntil { status()["planState"] as? String == "deferred" })
        #expect(try readStatus(file)["postponeCount"] as? Int == 0)
        detector.contextToReturn = .clear
        #expect(await waitUntil { status()["planState"] as? String == "break" })
        #expect(try readStatus(file)["postponeCount"] as? Int == 0)

        let nextScheduledBreak = Date().addingTimeInterval(120)
        scheduler.nextBreakTimeToReturn = nextScheduledBreak
        detector.contextToReturn = DetectionContext(cameraActive: true)
        coordinator.postponeActiveBreak()
        #expect(await waitUntil { status()["planState"] as? String == "postponed" })
        #expect(try readStatus(file)["nextBreakAt"] is NSNull)
        #expect(try readStatus(file)["postponeCount"] as? Int == 1)

        detector.contextToReturn = .clear
        #expect(await waitUntil { status()["nextBreakAt"] is String })
        #expect(try readStatus(file)["planState"] as? String == "postponed")

        detector.contextToReturn = DetectionContext(cameraActive: true)
        #expect(await waitUntil { status()["nextBreakAt"] is NSNull })
        #expect(try readStatus(file)["planState"] as? String == "postponed")

        detector.contextToReturn = .clear
        #expect(await waitUntil { status()["nextBreakAt"] is String })
        coordinator.pause(for: 120)
        publisher.refreshForPlanChange()
        #expect(try readStatus(file)["planState"] as? String == "postponed")
        #expect(try readStatus(file)["nextBreakAt"] is NSNull)
        coordinator.resume()
        #expect(await waitUntil { status()["nextBreakAt"] is String })

        coordinator.handleScreenLock()
        publisher.refreshForPlanChange()
        #expect(try readStatus(file)["planState"] as? String == "postponed")
        #expect(try readStatus(file)["nextBreakAt"] is NSNull)
        coordinator.handleScreenUnlock()
        #expect(await waitUntil { status()["nextBreakAt"] is String })

        coordinator.updatePreferences(AppPreferences(postponeReturnDelay: 0, idleDetectionEnabled: false))
        publisher.refreshForPlanChange()
        #expect(try readStatus(file)["planState"] as? String == "postponed")
        #expect(try readStatus(file)["nextBreakAt"] is NSNull)
        #expect(await waitUntil { status()["planState"] as? String == "break" })
        #expect(try readStatus(file)["nextBreakAt"] is NSNull)
        #expect(try readStatus(file)["postponeCount"] as? Int == 1)

        detector.contextToReturn = DetectionContext(cameraActive: true)
        coordinator.postponeActiveBreak()
        #expect(await waitUntil { status()["planState"] as? String == "postponed" })
        #expect(try readStatus(file)["postponeCount"] as? Int == 2)
        detector.contextToReturn = .clear
        #expect(await waitUntil { status()["planState"] as? String == "break" })
        #expect(try readStatus(file)["postponeCount"] as? Int == 2)

        coordinator.completeActiveBreak()
        #expect(await waitUntil { status()["planState"] as? String == "work" })
        #expect(try readStatus(file)["postponeCount"] as? Int == 0)
        #expect(try readStatus(file)["nextBreakAt"] as? String == ISO8601DateFormatter().string(from: nextScheduledBreak))
    }

    private func readStatus(_ file: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }
}
