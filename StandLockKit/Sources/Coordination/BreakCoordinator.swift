import Foundation
import StandLockCore
import Scheduling
import Detection
import Locking

/// Per-schedule counters that have to outlive a coordinator rebuild. Editing a schedule tears
/// the coordinator down and builds a new one, and every counter here lives on the instance: a
/// fresh one re-arms `dailyBreakCap` from zero, sends `intervalCycle` back to its first entry,
/// drops progressive enforcement to the base tier and forgets how far into the short-break run
/// the user was. A day change still clears all of it, in `rolloverIfNeeded`. Codable so it can
/// also outlive a quit: relaunching otherwise hands the user all of the above for free.
public struct EnforcementState: Codable, Sendable {
    public var dailyBreakCounts: [UUID: Int]
    public var escalationTiers: [UUID: Int]
    public var cycleIndices: [UUID: Int]
    public var repetitionIndices: [UUID: Int]
    /// Slots the outgoing coordinator was counting down to, by schedule. The interval is
    /// measured from whenever the rebuilt coordinator starts, so without this any restart -- a
    /// schedule edit, a Strict permission reading that flaps -- pushes the break out by however
    /// far into the interval the user already was. Keyed by schedule because the slot decides
    /// which break fires, and because a disabled schedule's slot has to wait out the rebuilds
    /// that exclude it: switching a schedule off and on again must not buy a fresh interval.
    public var pendingBreakDates: [UUID: Date]
    /// The schedule whose break was postponed and is still owed. Carried across a rebuild so a
    /// schedule edit during the wait cannot drop the break, but left out of `CodingKeys`: a
    /// postponed break does not survive a quit.
    public var postponedScheduleID: UUID?
    public var postponedScheduleCount: Int = 0
    public var postponedScheduleSlot: Date?
    public var waitingForRestReturn: RestReturnWait?
    public var continuousWorkStartedAt: Date?
    var canMigrateLegacyContinuousWorkStart = false
    var systemRest = SystemRestState()
    var postponedRound: ScheduledRestRound?
    var postponedAt: Date?
    var postponedWindowEnd: Date?
    var restObservation: RestObservation?
    var recentRestBoundaries: [RestObservationBoundary] = []
    var inputMonitoringAvailable = false
    var restObserverConfigured = false

    private enum CodingKeys: String, CodingKey {
        case dailyBreakCounts, escalationTiers, cycleIndices, repetitionIndices, pendingBreakDates, waitingForRestReturn
        case continuousWorkStartedAt
    }

    public init(dailyBreakCounts: [UUID: Int] = [:], escalationTiers: [UUID: Int] = [:],
                cycleIndices: [UUID: Int] = [:], repetitionIndices: [UUID: Int] = [:],
                pendingBreakDates: [UUID: Date] = [:], postponedScheduleID: UUID? = nil,
                postponedScheduleCount: Int = 0, postponedScheduleSlot: Date? = nil,
                waitingForRestReturn: RestReturnWait? = nil, continuousWorkStartedAt: Date? = nil) {
        self.dailyBreakCounts = dailyBreakCounts
        self.escalationTiers = escalationTiers
        self.cycleIndices = cycleIndices
        self.repetitionIndices = repetitionIndices
        self.pendingBreakDates = pendingBreakDates
        self.postponedScheduleID = postponedScheduleID
        self.postponedScheduleCount = postponedScheduleCount
        self.postponedScheduleSlot = postponedScheduleSlot
        self.waitingForRestReturn = waitingForRestReturn
        self.continuousWorkStartedAt = continuousWorkStartedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dailyBreakCounts = try container.decode([UUID: Int].self, forKey: .dailyBreakCounts)
        escalationTiers = try container.decode([UUID: Int].self, forKey: .escalationTiers)
        cycleIndices = try container.decode([UUID: Int].self, forKey: .cycleIndices)
        repetitionIndices = try container.decode([UUID: Int].self, forKey: .repetitionIndices)
        pendingBreakDates = try container.decode([UUID: Date].self, forKey: .pendingBreakDates)
        waitingForRestReturn = try container.decodeIfPresent(RestReturnWait.self, forKey: .waitingForRestReturn)
        continuousWorkStartedAt = try container.decodeIfPresent(Date.self, forKey: .continuousWorkStartedAt)
        canMigrateLegacyContinuousWorkStart = !container.contains(.continuousWorkStartedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(dailyBreakCounts, forKey: .dailyBreakCounts)
        try container.encode(escalationTiers, forKey: .escalationTiers)
        try container.encode(cycleIndices, forKey: .cycleIndices)
        try container.encode(repetitionIndices, forKey: .repetitionIndices)
        try container.encode(pendingBreakDates, forKey: .pendingBreakDates)
        try container.encodeIfPresent(waitingForRestReturn, forKey: .waitingForRestReturn)
        try container.encode(continuousWorkStartedAt, forKey: .continuousWorkStartedAt)
    }
}

/// A break no schedule owns: a Pomodoro break, later "take a break now". It runs the same idle
/// check, deferral, counting and overlay as a schedule break, at the base tier of `level`.
public struct ExternalBreak: Sendable, Equatable {
    public var duration: TimeInterval
    public var level: DisciplineLevel
    public var chip: PomodoroChip?

    public init(duration: TimeInterval, level: DisciplineLevel, chip: PomodoroChip? = nil) {
        self.duration = duration
        self.level = level
        self.chip = chip
    }
}

/// Who a break belongs to, so Done, Skip, Escape and Postpone work without a schedule.
private enum BreakSource {
    case schedule(Schedule, postponeCount: Int = 0, slot: Date? = nil)
    case external(ExternalBreak)

    var schedule: Schedule? {
        if case .schedule(let schedule, _, _) = self { return schedule }
        return nil
    }

    var postponeCount: Int {
        if case .schedule(_, let count, _) = self { return count }
        return 0
    }

    var scheduledSlot: Date? {
        if case .schedule(_, _, let slot) = self { return slot }
        return nil
    }
}

@MainActor
public final class BreakCoordinator {
    private let scheduler: any SchedulingEngine
    private let detector: any ContextDetecting
    private let locker: any LockPresenting

    private var fixedSchedules: [Schedule] = []
    private var flexibleSchedule: Schedule { preferences.flexibleWork.schedule }
    private var usesFlexibleWork: Bool { preferences.workScheduleMode == .flexible }
    private var activeSchedules: [Schedule] { usesFlexibleWork ? [flexibleSchedule] : fixedSchedules }
    private var flexibleWorkStarted = false
    private var workActivity: FlexibleWorkActivity?
    private let idleDetector = IdleDetector()
    private var preferences: AppPreferences = AppPreferences()
    private var repetitionTrackers: [UUID: RepetitionTracker] = [:]
    private var breakTimer: Task<Void, Never>?
    private var workTimeline = OrdinaryWorkTimeline()
    private var workObservation: (date: Date, task: Task<Void, Never>)?
    private var inputGap: InputObservationGap?
    private var inputCoverageBeganAt: Date?
    public private(set) var pausedUntil: Date?
    private var isPaused: Bool { pausedUntil != nil }
    private var systemRest = SystemRestState()
    private var systemRestTask: Task<Void, Never>?
    private var isSuspended: Bool { systemRest.active != nil }
    public var hasPendingSystemInterruption: Bool { isSuspended || !systemRest.settling.isEmpty }
    /// Every break that comes on screen is set here (`presentBreak`) and every end clears it, so
    /// the marker below sees all of them, whatever the source.
    private var currentBreak: BreakEvent? {
        didSet {
            if oldValue?.id != currentBreak?.id { currentBreakInvalidatedAt = nil }
            guard (oldValue == nil) != (currentBreak == nil) else { return }
            onBreakOnScreenChanged?(currentBreak?.scheduledAt)
        }
    }
    /// Told when a break comes on screen (its start) and when it leaves (nil). The app keeps the
    /// date on disk, so a launch can tell the last run died with a break up (`UncleanExit`).
    public var onBreakOnScreenChanged: ((Date?) -> Void)?
    /// The first break after an unclean exit waits for `notBefore` and opens at `level`. Nil once
    /// that break has opened; a rebuild reads it back and hands it on.
    public private(set) var launchGuard: LaunchGuard?
    private var currentBreakInvalidatedAt: Date?
    private var currentSource: BreakSource?
    private var currentSchedule: Schedule? { currentSource?.schedule }
    /// Whether the currently presented break offers the manual postpone action.
    private var activeBreakCanPostpone = false
    /// The break owed after a postpone, until it returns. The wait itself lives in `breakTimer`,
    /// which lock, sleep and pause cancel; this is what lets them start it again.
    private var postponedSchedule: (schedule: Schedule, count: Int, slot: Date?)?
    /// The first clear poll in the current postpone wait. A new call or a cancelled wait clears it.
    private var postponedClearSince: Date?
    private var postponedAt: Date?
    private var postponedWindowEnd: Date?
    /// The external break owed after a postpone. Not carried across a rebuild: a session's
    /// restore reopens its break from the saved phase.
    private var postponedExternal: ExternalBreak?
    /// A running Pomodoro session. While it exists the schedules arm nothing: its phase timer
    /// holds `breakTimer`, so the two can never both fire.
    private var pomodoro: PomodoroSession?
    /// Picked by the app at session start (S87); a session break uses its base tier.
    private var pomodoroLevel: DisciplineLevel = .gentle
    /// The session's break has used its one postpone. Kept apart from `activeBreakCanPostpone`
    /// because a lock takes the break off screen and the return opens it afresh.
    private var pomodoroBreakPostponed = false
    private var configuredPomodoroRestDuration: TimeInterval? {
        guard let pomodoro, pomodoro.phase.isBreak else { return nil }
        return pomodoro.duration(of: pomodoro.phase)
    }
    /// What a rebuild or a quit carries on. A focus cover that is waiting (deferred, postponed)
    /// has not run: it is handed on owed in full from now, as `beginSuspension` does, because
    /// restore keeps a cover's end and a stale one would shorten or credit it.
    public var pomodoroSession: PomodoroSession? {
        guard var session = pomodoro, session.configuration.cover == .focus, session.isCovered,
              currentBreak == nil, !locker.isShowing else { return pomodoro }
        session.phaseEnd = Date().addingTimeInterval(postponedExternal?.duration ?? session.duration(of: session.phase))
        return session
    }
    private var statistics: BreakStatistics = BreakStatistics()
    private var dailyBreakCounts: [UUID: Int] = [:]
    private var escalationTiers: [UUID: Int] = [:]
    private var cycleIndices: [UUID: Int] = [:]
    /// Which schedule the armed break timer targets. A menu skip of a not-yet-fired break has
    /// to advance that schedule's cycle; cleared whenever the timer is cancelled or the break
    /// becomes active, so a slot can never advance twice.
    private var pendingBreakScheduleID: UUID?
    /// When the pending slot is due. Kept so a skip that is not allowed to reset the interval
    /// can measure the next one from the slot it skipped instead of from the moment of the skip.
    private var pendingBreakDate: Date?
    /// True only while the deferral poll loop owns `breakTimer`. That loop is suspended between
    /// polls, so anything that re-arms the timer cancels it and drops the deferred break.
    private var isDeferringBreak = false
    private var isStartingBreakEarly = false
    /// A slot carried in from the coordinator this one replaces, consumed by the first
    /// `scheduleNextBreak` after `start`. Kept apart from `pendingBreakDate` so it can re-arm
    /// once and only once: a slot left in play would pin every later break to the same date.
    private var restoredPendingBreaks: [UUID: Date] = [:]
    /// Carried slots of schedules this coordinator was not given, handed on untouched by
    /// `captureEnforcementState` so they are still there when the schedule is switched back on.
    private var dormantPendingBreaks: [UUID: Date] = [:]
    /// A carried postponed break whose schedule this coordinator was not given, handed on the
    /// same way as `dormantPendingBreaks`.
    private var dormantPostponedSchedule: (id: UUID, count: Int, slot: Date?)?
    /// Carried short-break positions of schedules this coordinator was not given, handed on the
    /// same way: with every schedule off the coordinator still runs, for a Pomodoro session.
    private var dormantRepetitionIndices: [UUID: Int] = [:]
    private var ordinaryRound: ScheduledRestRound?
    private var continuousWorkStartedAt: Date?
    private var restObservation: RestObservation?
    private var recentRestBoundaries: [RestObservationBoundary] = []
    private var restPresentation: RestPresentation?
    private var roundInteraction: RestRoundInteraction?
    private var idleReturnProposal: ConfirmedRestReturn?
    private var idleReturnTask: Task<Void, Never>?
    private var presence = DeskPresenceInference()
    private var returnAfterDue: (roundID: UUID, observation: RestObservation, earliest: Date, at: Date)?
    private var waitingForRestReturn: RestReturnWait?
    private var restTailTimer: Task<Void, Never>?
    private var inputMonitoringAvailable = false
    private var restObserverConfigured = false
    private var sawSharingDeferral = false
    private var priorDayRound: (id: UUID, day: Date, capAvailable: Bool)?
    private var deferredRollover: DeferredRestRollover?
    private var rolloverDeliveryTask: Task<Void, Never>?
    private var deferredExplicitRestLog: DeferredExplicitRestLog?
    private var explicitRestLogTask: Task<Void, Never>?
    public var onStatisticsUpdated: ((BreakStatistics) -> Void)?
    public var onRestInputBoundary: (() -> Void)?
    public var onRestInterval: ((RestInterval) -> Void)?
    public var onWorkInterval: ((WorkInterval, InputObservationGap?) -> Void)?
    public var onInputObservationGap: ((InputObservationGap) -> Void)?
    public var onEnforcementStateChanged: (() -> Void)?
    public var onPriorDayCompletion: ((UUID, Date) -> Void)?
    public var onPriorDaySkip: ((UUID, Date) -> Void)?
    public var currentStatistics: BreakStatistics { statistics }
    public var exercises: [Exercise] = []

    /// Floor between a skip and the break it schedules, for the case where the anchored slot
    /// has already gone by.
    private static let minimumLeadTime: TimeInterval = 60
    private static let minimumIdleCredit: TimeInterval = 60
    private static let unownedRestThreshold: TimeInterval = 300
    private static let fullscreenLookback: TimeInterval = 300
    private static let fullscreenTail: TimeInterval = 120
    private static let briefFullscreen: TimeInterval = 1

    private let deferralPollingInterval: TimeInterval
    /// How long before a break `.breakCue(.approaching)` plays.
    private let cueLead: TimeInterval
    private let eventContinuation: AsyncStream<CoordinatorEvent>.Continuation
    public nonisolated let events: AsyncStream<CoordinatorEvent>

    public init(scheduler: any SchedulingEngine, detector: any ContextDetecting,
                locker: any LockPresenting, deferralPollingInterval: TimeInterval = 10,
                cueLead: TimeInterval = 60) {
        var continuation: AsyncStream<CoordinatorEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventContinuation = continuation
        self.scheduler = scheduler
        self.detector = detector
        self.locker = locker
        self.deferralPollingInterval = deferralPollingInterval
        self.cueLead = cueLead
    }

    /// Pass previously persisted `statistics` so a relaunch during the day keeps today's
    /// counters instead of restarting them from zero.
    public func start(with schedules: [Schedule], preferences: AppPreferences,
                      statistics: BreakStatistics = BreakStatistics(),
                      restoring state: EnforcementState = EnforcementState(),
                      pomodoro carried: (session: PomodoroSession, level: DisciplineLevel)? = nil,
                      launchGuard: LaunchGuard? = nil, now: Date = Date()) {
        // First: the carried session below reopens its covered phase through the guard.
        self.launchGuard = launchGuard
        self.fixedSchedules = schedules
        self.preferences = preferences
        self.statistics = statistics
        systemRest = state.systemRest
        if let deadline = systemRest.pausedUntil {
            pausedUntil = deadline
            eventContinuation.yield(.schedulePaused(until: deadline))
        }
        restObservation = state.restObservation
        recentRestBoundaries = state.recentRestBoundaries
        inputMonitoringAvailable = state.inputMonitoringAvailable
        restObserverConfigured = state.restObserverConfigured
        beginInputCoverage(at: now)
        waitingForRestReturn = state.waitingForRestReturn
        continuousWorkStartedAt = state.continuousWorkStartedAt
        if continuousWorkStartedAt == nil, state.canMigrateLegacyContinuousWorkStart {
            continuousWorkStartedAt = bestEffortLegacyContinuousWorkStart(from: state, now: now)
        }
        dailyBreakCounts = state.dailyBreakCounts
        escalationTiers = state.escalationTiers
        cycleIndices = state.cycleIndices
        for schedule in schedules + [flexibleSchedule] {
            if let rule = schedule.repetitionRule {
                repetitionTrackers[schedule.id] = RepetitionTracker(
                    rule: rule, currentBreakIndex: state.repetitionIndices[schedule.id] ?? 0
                )
            }
        }
        dormantRepetitionIndices = state.repetitionIndices.filter { repetitionTrackers[$0.key] == nil }
        restoredPendingBreaks = state.pendingBreakDates.filter { $0.key != FlexibleWorkSettings.scheduleID }
        invalidateInterruptedRounds(at: now)
        if let carried, isSuspended {
            pomodoro = carried.session
            pomodoroLevel = Self.sessionLevel(carried.level, for: carried.session.configuration)
            emitPomodoro()
            return
        }
        if let carried {
            // A rebuild during a session: the schedules start fresh after it (S88), so only the
            // slots of schedules not running now are kept. Arming them first would move the
            // progress anchor twice.
            let active = Set(activeSchedules.map(\.id))
            dormantPendingBreaks.merge(restoredPendingBreaks.filter { !active.contains($0.key) && $0.value > Date() }) { kept, _ in kept }
            restoredPendingBreaks = [:]
            restorePomodoro(carried.session, level: carried.level, now: now)
            return
        }
        if let id = state.postponedScheduleID {
            let count = max(1, state.postponedScheduleCount)
            if let schedule = activeSchedules.first(where: { $0.id == id && $0.isEnabled }) {
                postponedSchedule = (schedule, count, state.postponedScheduleSlot)
                ordinaryRound = state.postponedRound ?? ScheduledRestRound(
                    scheduleID: id, dueAt: state.postponedScheduleSlot ?? now,
                    workStartedAt: now, target: currentBreakDuration(for: schedule))
                postponedAt = state.postponedAt
                postponedWindowEnd = state.postponedWindowEnd
                eventContinuation.yield(.breakDeferred(.postponed, nextAttempt: Date().addingTimeInterval(deferralPollingInterval)))
            } else {
                dormantPostponedSchedule = (id, count, state.postponedScheduleSlot)
            }
        }
        closePendingRestInterval()
        if hasPendingSystemInterruption {
            if !isSuspended {
                settleSystemRest(now: now)
            }
        } else if isPaused {
            armPauseTimer(now: now, expiredReason: .expired)
        } else {
            rearm(now: now)
        }
    }

    private func bestEffortLegacyContinuousWorkStart(from state: EnforcementState, now: Date) -> Date? {
        state.pendingBreakDates.compactMap { id, due in
            guard due > now, let schedule = activeSchedules.first(where: { $0.id == id && $0.isEnabled }),
                  isWithinWorkWindow(schedule, at: now) else { return nil }
            return due.addingTimeInterval(-schedule.interval(at: state.cycleIndices[id, default: 0]))
        }.min()
    }

    private func beginContinuousWorkEpisodeIfNeeded(at now: Date) {
        guard continuousWorkStartedAt == nil, pomodoro == nil, currentBreak == nil, postponedSchedule == nil,
              !isSuspended, !isPaused, !isDeferringBreak, breakTimer != nil, pendingBreakDate != nil,
              workSchedules.contains(where: { isWithinWorkWindow($0, at: now) }) else { return }
        continuousWorkStartedAt = now
    }

    private func endContinuousWorkEpisode() {
        continuousWorkStartedAt = nil
    }

    /// Read this before `stop()`, which clears `escalationTiers` on its way out.
    public func captureEnforcementState() -> EnforcementState {
        // A restored postponed break skips `scheduleNextBreak`, so restored slots can still be unconsumed.
        var pendingBreakDates = dormantPendingBreaks.merging(restoredPendingBreaks) { current, _ in current }
        if !isStartingBreakEarly, let id = pendingBreakScheduleID, let date = pendingBreakDate {
            pendingBreakDates[id] = date
        }
        var state = EnforcementState(
            dailyBreakCounts: dailyBreakCounts,
            escalationTiers: escalationTiers,
            cycleIndices: cycleIndices,
            repetitionIndices: dormantRepetitionIndices.merging(repetitionTrackers.mapValues(\.currentBreakIndex)) { _, live in live },
            pendingBreakDates: pendingBreakDates,
            postponedScheduleID: postponedSchedule?.schedule.id ?? dormantPostponedSchedule?.id,
            postponedScheduleCount: postponedSchedule?.count ?? dormantPostponedSchedule?.count ?? 0,
            postponedScheduleSlot: postponedSchedule?.slot ?? dormantPostponedSchedule?.slot,
            waitingForRestReturn: waitingForRestReturn,
            continuousWorkStartedAt: continuousWorkStartedAt
        )
        state.systemRest = systemRest
        state.systemRest.pausedUntil = pausedUntil
        state.postponedRound = postponedSchedule == nil ? nil : ordinaryRound
        state.postponedAt = postponedAt
        state.postponedWindowEnd = postponedWindowEnd
        state.restObservation = restObservation
        state.recentRestBoundaries = recentRestBoundaries
        state.inputMonitoringAvailable = inputMonitoringAvailable
        state.restObserverConfigured = restObserverConfigured
        return state
    }

    /// The ordinary schedule's state for local readers. A postpone can have a countdown and
    /// still be a postponed break, even though the menu bar displays only the countdown.
    public func localStatus(now: Date = Date()) -> (
        planState: LocalStatusSnapshot.PlanState, nextBreakAt: Date?, postponeCount: Int,
        continuousWorkStartedAt: Date?
    ) {
        if pomodoro != nil { return (.inactive, nil, 0, nil) }
        if currentBreak != nil {
            return (currentSchedule == nil ? .inactive : .breakActive, nil, currentSource?.postponeCount ?? 0,
                    currentSchedule == nil ? nil : continuousWorkStartedAt)
        }
        if let postponedSchedule {
            let returnAt = postponedClearSince.map { postponeReturnDate(since: $0) }
            return (.postponed, returnAt.flatMap { $0 > now ? $0 : nil }, postponedSchedule.count,
                    continuousWorkStartedAt)
        }
        if isSuspended { return (.inactive, nil, 0, nil) }
        if isPaused { return (.paused, nil, 0, continuousWorkStartedAt) }
        if isDeferringBreak { return (.deferred, nil, 0, continuousWorkStartedAt) }
        guard breakTimer != nil, let pendingBreakDate else { return (.inactive, nil, 0, nil) }

        let inWorkWindow = workSchedules.contains { isWithinWorkWindow($0, at: now) }
        guard inWorkWindow else { return (.inactive, pendingBreakDate > now ? pendingBreakDate : nil, 0, nil) }
        return (.work, pendingBreakDate > now ? pendingBreakDate : nil, 0, continuousWorkStartedAt)
    }

    public func stop(now: Date = Date()) {
        finishStatisticsCapture(at: now)
        breakTimer?.cancel()
        breakTimer = nil
        pausedUntil = nil
        clearPendingBreak()
        postponedSchedule = nil
        postponedExternal = nil
        pomodoro = nil
        if locker.isShowing { locker.dismissOverlay() }
        currentBreak = nil
        currentSource = nil
        endContinuousWorkEpisode()
        escalationTiers.removeAll()
        restTailTimer?.cancel()
        restTailTimer = nil
        systemRestTask?.cancel()
        systemRestTask = nil
        finishRestPresentation(at: now, evidence: .interruption, outcome: nil)
        resolveDeferredExplicitRestLog(through: now)
        restObservation = nil
        inputMonitoringAvailable = false
        presence = DeskPresenceInference()
    }

    /// Ignored while a Pomodoro session runs: stop the session instead.
    public func pause(for duration: TimeInterval, now: Date = Date()) {
        guard pomodoro == nil else { return }
        if currentBreak == nil, waitingForRestReturn == nil {
            recordExplicitRestInput(at: now)
        }
        pause(until: now.addingTimeInterval(duration), now: now)
    }

    public func pause(until deadline: Date, now: Date = Date()) {
        pause(until: deadline, now: now, expiredReason: .automatic)
    }

    public func restorePause(until deadline: Date, now: Date = Date()) {
        pause(until: deadline, now: now, expiredReason: .expired)
    }

    private func pause(until deadline: Date, now: Date, expiredReason: ScheduleResumeReason) {
        // Pause and the phase timer share `breakTimer`; a session is stopped, not paused.
        guard pomodoro == nil else { return }
        breakTimer?.cancel()
        breakTimer = nil
        clearPendingBreak()
        flexibleWorkStarted = false
        if pausedUntil != deadline {
            closePausePeriod(at: now)
            if now < deadline { systemRest.pauses.append(DateInterval(start: now, end: deadline)) }
        }
        pausedUntil = deadline
        eventContinuation.yield(.schedulePaused(until: deadline))
        armPauseTimer(now: now, expiredReason: expiredReason)
        refreshWorkHistory(at: now)
    }

    private func armPauseTimer(now: Date, expiredReason: ScheduleResumeReason) {
        guard let pausedUntil, !hasPendingSystemInterruption else { return }
        let remaining = pausedUntil.timeIntervalSince(now)
        guard remaining > 0 else {
            resume(reason: expiredReason, now: now)
            return
        }
        breakTimer = Task {
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            resume(reason: .automatic)
        }
    }

    public func resume(reason: ScheduleResumeReason = .manual, now: Date = Date()) {
        let wasPaused = isPaused
        closePausePeriod(at: now)
        pausedUntil = nil
        if wasPaused {
            eventContinuation.yield(.scheduleResumed(reason))
        }
        rearm(now: now)
    }

    /// Rolls the daily counters over when the calendar day has changed. Safe to call often --
    /// it is a no-op while the recorded day is still the current one.
    public func refreshDailyRollover(now: Date = Date()) {
        guard rolloverIfNeeded(now: now) else { return }
        defer { refreshWorkHistory(at: now) }
        guard !isPaused, !isSuspended, !isDeferringBreak, !isStartingBreakEarly, currentBreak == nil else { return }
        if pendingBreakScheduleID != nil, let due = pendingBreakDate {
            if due > now {
                let dayStart = Calendar.current.startOfDay(for: now)
                let hasEarlierCandidate = restObservation?.candidate.map { $0.at < dayStart } == true
                let waitsForDelivery = preferences.idleDetectionEnabled && inputMonitoringAvailable && idleReturnProposal == nil
                if waitsForDelivery || hasEarlierCandidate || idleReturnProposal != nil || roundInteraction != nil {
                    deferRestRollover(now: now, dayStart: dayStart, waitsForDelivery: waitsForDelivery)
                    return
                }
            } else if restObserverConfigured || idleReturnProposal != nil || roundInteraction != nil {
                return
            }
        }
        scheduleNextBreak(now: now)
    }

    @discardableResult
    private func rolloverIfNeeded(now: Date = Date()) -> Bool {
        let retiringDate = statistics.date
        guard statistics.resetDailyIfNeeded(currentDate: now) else { return false }
        if let round = ordinaryRound, let schedule = activeSchedules.first(where: { $0.id == round.scheduleID }) {
            priorDayRound = (round.id, retiringDate, !isCapReached(schedule))
        }
        statistics.resetWeeklyIfNeeded(currentDate: now)
        dailyBreakCounts.removeAll()
        // Progressive enforcement escalates within a day; a new day starts from the base tier.
        escalationTiers.removeAll()
        // Every day starts the interval cycle from its first entry.
        cycleIndices.removeAll()
        onStatisticsUpdated?(statistics)
        eventContinuation.yield(.statisticsUpdated(statistics))
        return true
    }

    private func updateStatistics(now: Date = Date(), _ mutate: (inout BreakStatistics) -> Void) {
        rolloverIfNeeded(now: now)
        mutate(&statistics)
        onStatisticsUpdated?(statistics)
        eventContinuation.yield(.statisticsUpdated(statistics))
    }

    public func handleSystemSleep(now: Date = Date()) {
        beginSuspension(.sleep, now: now)
    }

    public func handleSystemWake(now: Date = Date()) {
        endSuspension(.sleep, now: now)
    }

    public func handleScreenLock(now: Date = Date()) {
        beginSuspension(.screenLock, now: now)
    }

    public func handleScreenUnlock(now: Date = Date()) {
        endSuspension(.screenLock, now: now)
    }

    private func beginSuspension(_ reason: SystemRestInterruption.Cause, now: Date) {
        if handleClosedSystemBoundary(reason, started: true, at: now) { return }
        if let previousStart = systemRest.active?.start {
            systemRest.active?.observe(reason, started: true, at: now)
            if systemRest.active?.start != previousStart {
                systemRest.active?.updatePreInterruptionObservation()
            }
            closeSystemRestIfClear()
            return
        }
        onRestInputBoundary?()
        let interruptedRound = captureInterruptedRound(at: now)
        let observation = restObservation(at: now)
        var recentBoundaries = recentRestBoundaries
        if let restObservation { recentBoundaries.append(.init(at: restObservation.quietSince, observation: restObservation)) }
        systemRest.active = SystemRestInterruption(cause: reason, at: now, round: interruptedRound,
            observation: observation, observationOwner: restLogOwner(at: now)?.0,
            recentBoundaries: recentBoundaries, pomodoroSince: pomodoro?.startedAt)
        presence.invalidateInput(through: now)
        let confirmedReturn = idleReturnProposal.flatMap { $0.at <= now ? $0 : nil }
        clearIdleReturnProposal()
        if waitingForRestReturn != nil { closePendingRestInterval() }
        replaceRestObservation(with: nil, at: now)
        if let log = deferredExplicitRestLog, now < log.cutoff {
            deferredExplicitRestLog?.interruptedAt = min(now, log.interruptedAt ?? now)
        }
        finishInputCoverage(at: now)
        flexibleWorkStarted = false
        if var session = pomodoro, session.isCovered, !locker.isShowing {
            session.phaseEnd = now.addingTimeInterval(postponedExternal?.duration ?? session.duration(of: session.phase))
            pomodoro = session
        }
        if let confirmed = confirmedReturn ?? confirmedLateReturnForSuspension(at: now) {
            systemRest.active?.prefix = observation.map { prefix in
                ScreenLockRestPrefix(observation: RestObservation(quietSince: max(prefix.quietSince, confirmed.at),
                                                                      candidate: prefix.candidate))
            }
            systemRest.active?.round = nil
            returnAfterDue = nil
            settleIdleRound(confirmed.round, schedule: confirmed.schedule, at: confirmed.completedAt,
                            returnAt: confirmed.at, observation: confirmed.observation)
        } else {
            breakTimer?.cancel()
            breakTimer = nil
            clearPendingBreak()
            if let event = currentBreak {
                locker.dismissOverlay()
                if currentSource?.schedule == nil, pomodoro == nil {
                    eventContinuation.yield(.breakSkipped(event))
                    countSkippedBreak(now: now)
                }
            }
            currentBreak = nil
            currentSource = nil
            restPresentation = nil
        }
        if usesFlexibleWork && pomodoro == nil { eventContinuation.yield(.scheduleIdle) }
        refreshWorkHistory(at: now)
    }

    private func endSuspension(_ reason: SystemRestInterruption.Cause, now: Date) {
        if handleClosedSystemBoundary(reason, started: false, at: now) { return }
        systemRest.active?.observe(reason, started: false, at: now)
        closeSystemRestIfClear()
    }

    private func closeSystemRestIfClear() {
        guard var interruption = systemRest.active, interruption.closeIfClear(),
              let clearAt = interruption.closedAt else { return }
        systemRest.active = nil
        if let start = interruption.pomodoroSince, start < clearAt {
            interruption.pomodoroPeriods.append(DateInterval(start: start, end: clearAt))
        }
        interruption.pomodoroSince = nil
        var closed = interruption.closedSnapshot(at: clearAt)
        let lockHistory = closed.refreshScreenHistory()
        systemRest.closed.append(closed)
        if let input = interruption.returnsWhileSuspended.filter({ $0.key >= clearAt }).min(by: { $0.key < $1.key }) {
            interruption.firstReturn = (input.key, input.value)
        }
        interruption.returnsWhileSuspended.removeAll()
        for interval in lockHistory { onRestInterval?(interval) }

        beginInputCoverage(at: clearAt)
        beginRestObservation(at: clearAt)
        interruption.waitsForDelivery = onRestInputBoundary != nil
        systemRest.settling.append(interruption)
        onRestInputBoundary?()
        settleSystemRest(now: clearAt)
        if let pomodoro {
            catchUpPomodoro(awayFrom: max(interruption.start, pomodoro.startedAt), to: clearAt)
        }
    }

    private func handleClosedSystemBoundary(_ reason: SystemRestInterruption.Cause,
                                            started: Bool, at date: Date) -> Bool {
        guard let index = systemRest.closed.lastIndex(where: { $0.span.contains(date) }),
              systemRest.active.map({ date < $0.start }) ?? true else { return false }
        if started, date == systemRest.closed[index].span.end,
           !systemRest.closed[index].hasStart(reason, at: date) { return false }
        if reason == .screenLock {
            let updates = systemRest.closed[index].recordScreenBoundary(started: started, at: date)
            for interval in updates { onRestInterval?(interval) }
        }
        return true
    }

    private func closePausePeriod(at date: Date) {
        guard let interval = systemRest.pauses.last, interval.end == pausedUntil, date < interval.end else { return }
        systemRest.pauses.removeLast()
        if interval.start < date {
            systemRest.pauses.append(DateInterval(start: interval.start, end: date))
        }
    }

    private func workWindowEnd(for schedule: Schedule, at date: Date) -> Date? {
        guard schedule.id != FlexibleWorkSettings.scheduleID else { return nil }
        let coverage = OrdinaryWorkTimeline.Coverage.fixed([schedule], .current)
        guard coverage.includes(date) else { return nil }
        let horizon = Calendar.current.date(byAdding: .day, value: 8, to: date) ?? date + 8 * 86_400
        var cursor = date
        while let boundary = coverage.nextBoundary(after: cursor), boundary <= horizon {
            if !coverage.includes(boundary) { return boundary }
            cursor = boundary
        }
        return nil
    }

    private func canResumePostponed(schedule: Schedule, at date: Date) -> Bool {
        (postponedWindowEnd.map { date < $0 } ?? true) && isWithinWorkWindow(schedule, at: date)
    }

    private func captureInterruptedRound(at date: Date) -> SystemRestInterruption.Round? {
        guard let ordinaryRound else { return nil }
        if let event = currentBreak, let schedule = currentSchedule {
            return .init(round: ordinaryRound, schedule: schedule, phase: .showing(event, restPresentation),
                         usesIdleCredit: preferences.idleDetectionEnabled, windowEnd: nil,
                         invalidatedAt: currentBreakInvalidatedAt)
        }
        guard let postponedSchedule else { return nil }
        let schedule = postponedSchedule.schedule
        let deferredAt = postponedAt ?? date
        let eligibleFrom = max(ordinaryRound.workStartedAt, deferredAt,
                               windowStart(for: schedule, at: deferredAt) ?? ordinaryRound.workStartedAt)
        return .init(round: ordinaryRound, schedule: schedule,
                     phase: .postponed(eligibleFrom: eligibleFrom, count: postponedSchedule.count, slot: postponedSchedule.slot),
                     usesIdleCredit: preferences.idleDetectionEnabled,
                     windowEnd: postponedWindowEnd ?? workWindowEnd(for: schedule, at: deferredAt))
    }

    private func invalidateInterruptedRounds(at date: Date) {
        let eligibleIDs = Set(activeSchedules.filter(\.isEnabled).map(\.id))
        if let id = currentSchedule?.id, !eligibleIDs.contains(id) {
            currentBreakInvalidatedAt = currentBreakInvalidatedAt ?? date
        }
        systemRest.invalidateRounds(except: eligibleIDs, at: date)
    }

    private func observeSystemRestInput(_ event: RestInputEvent) -> Bool {
        let input: (earliest: Date, latest: Date)?
        switch event {
        case .returned(let at): input = (at, at)
        case .estimatedReturn(let earliest, let latest) where earliest <= latest: input = (earliest, latest)
        default: input = nil
        }
        if let active = systemRest.active {
            if let input, inputMonitoringAvailable, input.earliest >= active.start {
                systemRest.active?.returnsWhileSuspended[input.earliest] = input.latest
            }
            let cutoff = active.round?.presentation?.1?.shownAt ?? active.start
            systemRest.active?.prefix?.observe(event, through: cutoff)
        }
        let isPending = !systemRest.settling.isEmpty
        for index in systemRest.settling.indices {
            guard let clearAt = systemRest.settling[index].closedAt else { continue }
            if let cutoff = systemRest.settling[index].prefixCutoff {
                systemRest.settling[index].prefix?.observe(event, through: cutoff)
            }
            if let input, inputMonitoringAvailable, input.earliest >= clearAt,
               systemRest.settling[index].firstReturn.map({ input.earliest < $0.earliest }) ?? true {
                systemRest.settling[index].firstReturn = input
            }
        }
        revisePublishedLockPrefixes(with: event)
        if isPending {
            systemRestTask?.cancel()
            systemRestTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                self?.settleSystemRest(now: Date())
            }
        }
        return isPending
    }

    private func revisePublishedLockPrefixes(with event: RestInputEvent) {
        let input: (earliest: Date, latest: Date)
        switch event {
        case .returned(let at): input = (at, at)
        case .estimatedReturn(let earliest, let latest) where earliest <= latest: input = (earliest, latest)
        default: return
        }
        for index in systemRest.publishedPrefixes.indices.reversed() {
            let interval = systemRest.publishedPrefixes[index]
            if input.earliest > interval.end { break }
            let limit = interval.observedFrom ?? interval.end
            let start = min(input.latest, limit)
            guard input.earliest <= limit, start > interval.start else { continue }
            let revised = RestInterval(id: interval.id, scheduleID: interval.scheduleID, start: start,
                end: interval.end, startEvidence: interval.startEvidence, endEvidence: interval.endEvidence,
                observedFrom: interval.observedFrom, observedUntil: interval.observedUntil, outcome: interval.outcome,
                isReminderOnly: interval.isReminderOnly, knownThrough: interval.knownThrough)
            systemRest.publishedPrefixes[index] = revised
            onRestInterval?(revised)
        }
    }

    private func settleSystemRest(now: Date) {
        systemRestTask?.cancel()
        systemRestTask = nil
        finishReadySystemRest(now: now)
        guard let deadline = systemRest.settling.first?.verdictDeadline(after: now) else { return }
        systemRestTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            guard let self, !Task.isCancelled else { return }
            self.onRestInputBoundary?()
            guard !Task.isCancelled else { return }
            self.settleSystemRest(now: max(Date(), deadline))
        }
    }

    private func finishReadySystemRest(now: Date) {
        var resumeAt: Date?
        var returnInput: (earliest: Date, latest: Date)?
        while let first = systemRest.settling.first, let clearAt = first.closedAt {
            if first.verdictDeadline(after: now) != nil { break }
            systemRest.settling.removeFirst()
            finishInterruptedRound(first)
            publishLockPrefix(first)
            resumeAt = clearAt
            returnInput = first.firstReturn
            if hasPendingSystemInterruption, let input = returnInput {
                _ = acceptRestReturn(earliest: input.earliest, latest: input.latest, resumeWork: false)
            }
        }
        guard let resumeAt, !hasPendingSystemInterruption, pomodoro == nil else { return }
        let rearmAt = max(resumeAt, systemRest.explicitResumeAt ?? resumeAt)
        systemRest.explicitResumeAt = nil
        if isPaused {
            armPauseTimer(now: rearmAt, expiredReason: .expired)
        } else {
            rearm(now: rearmAt)
        }
        if let input = returnInput {
            if !acceptRestReturn(earliest: input.earliest, latest: input.latest) {
                observeRestReturn(earliest: input.earliest, latest: input.latest)
            }
        }
    }

    private func publishLockPrefix(_ interruption: SystemRestInterruption) {
        guard interruption.round?.presentation == nil, let cutoff = interruption.prefixCutoff,
              let prefix = interruption.prefix else { return }
        let start = prefix.start(through: cutoff)
        guard start < cutoff else { return }
        let interval = RestInterval(id: prefix.id, scheduleID: interruption.round?.schedule.id,
            start: start, end: cutoff, startEvidence: .inputEstimate, endEvidence: .screenLocked)
        systemRest.publishedPrefixes.append(interval)
        onRestInterval?(interval)
    }

    private func finishInterruptedRound(_ interruption: SystemRestInterruption) {
        guard let clearAt = interruption.closedAt else { return }
        rolloverIfNeeded(now: max(clearAt, statistics.date))
        if interruption.directLockStart == nil, interruption.round?.presentation == nil,
           let observation = interruption.interruptedObservation {
            let end = min(interruption.start, observation.candidate?.at ?? interruption.start)
            emitQuietInterval(observation, until: end, evidence: .interruption, outcome: nil,
                              owner: interruption.observationOwner)
        }
        guard let captured = interruption.round else { return }
        let round = captured.round
        let hadLock = interruption.locks.contains { lock in lock.end.map { $0 > lock.start } ?? false }
        let eligibleThrough = hadLock ? min(clearAt, captured.invalidatedAt ?? clearAt) : clearAt
        let lockCredit = interruption.ordinaryLocks(through: eligibleThrough).flatMap { $0.excluding(systemRest.pauses) }
        let completion: Date?
        let event: BreakEvent
        switch captured.phase {
        case .showing(let shown, let presentation):
            event = shown
            let deadline = deadline(for: shown)
            let before = min(interruption.start, eligibleThrough)
            if deadline <= before {
                completion = hadLock ? deadline : interruption.start
            } else {
                completion = thresholdInLocks(needed: deadline.timeIntervalSince(before), spans: lockCredit)
            }
            if let presentation, interruption.start >= presentation.shownAt {
                let lockPrefix = interruption.directLockStart == nil ? nil : interruption.prefix
                let start = lockPrefix?.start(through: presentation.shownAt) ?? presentation.start
                let recorded = hadLock || completion != nil ||
                    interruption.start.timeIntervalSince(presentation.shownAt) >= Self.briefFullscreen ||
                    interruption.start.timeIntervalSince(start) >= round.target
                let outcome: RestInterval.Outcome? = completion != nil ? .completed
                    : captured.invalidatedAt == nil || !hadLock ? .skipped : nil
                let interval = presentation.interval(endingAt: interruption.start,
                    evidence: interruption.directLockStart != nil ? .screenLocked : .interruption,
                    outcome: outcome, isReminderOnly: !recorded, startingAt: start)
                if lockPrefix != nil, start < presentation.shownAt {
                    systemRest.publishedPrefixes.append(interval)
                }
                onRestInterval?(interval)
            }
        case .postponed(let eligibleFrom, let count, let slot):
            guard interruption.start >= eligibleFrom,
                  captured.windowEnd.map({ interruption.start < $0 }) ?? true,
                  isWithinWorkWindow(captured.schedule, at: interruption.start) else {
                dropPostponedSchedule()
                ordinaryRound = nil
                systemRest.discardLaterCopies(of: round.id)
                return
            }
            event = BreakEvent(scheduledAt: round.dueAt, duration: round.target,
                               level: captured.schedule.disciplineLevel, scheduleId: round.scheduleID)
            var credit: TimeInterval = 0
            if captured.usesIdleCredit, let cutoff = interruption.prefixCutoff, let prefix = interruption.prefix,
               cutoff < eligibleThrough {
                let start = max(eligibleFrom, prefix.start(through: cutoff))
                if start < cutoff, let contiguous = DateInterval(start: start, end: cutoff)
                        .excluding(systemRest.pauses).last, contiguous.end == cutoff,
                   contiguous.duration >= Self.minimumIdleCredit {
                    credit = contiguous.duration
                }
            }
            completion = thresholdInLocks(needed: max(0, round.target - credit), spans: lockCredit)
            if completion == nil, captured.invalidatedAt == nil,
               captured.windowEnd.map({ clearAt < $0 }) ?? true,
               let liveSchedule = activeSchedules.first(where: { $0.id == round.scheduleID && $0.isEnabled }),
               isWithinWorkWindow(liveSchedule, at: clearAt) {
                postponedSchedule = (liveSchedule, count, slot)
                postponedWindowEnd = captured.windowEnd
                ordinaryRound = round
                return
            }
            dropPostponedSchedule()
        }

        systemRest.discardLaterCopies(of: round.id)
        ordinaryRound = nil
        if let completion {
            recordScheduleCompletion(captured.schedule)
            if Calendar.current.isDate(completion, inSameDayAs: statistics.date) {
                countCompletedBreak(now: completion)
            } else {
                onPriorDayCompletion?(round.id, completion)
            }
            eventContinuation.yield(.breakCompleted(event))
            if preferences.soundAfterBreak { eventContinuation.yield(.breakCue(.ended)) }
            if captured.invalidatedAt == nil, pomodoro == nil {
                beginWaitingForRestReturn(round, completedAt: completion, pendingInterval: nil)
            }
        } else if captured.presentation != nil, captured.invalidatedAt == nil || !hadLock {
            let skippedAt = interruption.locks.compactMap(\.end).max() ?? interruption.start
            if Calendar.current.isDate(skippedAt, inSameDayAs: statistics.date) {
                countSkippedBreak(now: skippedAt)
            } else {
                onPriorDaySkip?(round.id, skippedAt)
            }
            eventContinuation.yield(.breakSkipped(event))
            onEnforcementStateChanged?()
        }
    }

    private func thresholdInLocks(needed: TimeInterval, spans: [DateInterval]) -> Date? {
        var remaining = needed
        for span in spans {
            if remaining <= span.duration { return span.start + remaining }
            remaining -= span.duration
        }
        return nil
    }

    public var isWaitingForWork: Bool { workActivity != nil }

    /// Both the activity poll and the menu action use the same waiting state, so only one wins.
    public func startWork(now: Date = Date()) {
        guard workActivity != nil, !isCapReached(flexibleSchedule) else { return }
        flexibleWorkStarted = true
        scheduleNextBreak(now: now)
    }

    func observeWorkInput(lastInputAt: Date?, now: Date) {
        if workActivity?.isReady(lastInputAt: lastInputAt, now: now) == true {
            startWork(now: now)
        }
    }

    private func waitForWork(now: Date) {
        workActivity = FlexibleWorkActivity(waitingSince: now)
        breakTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                let now = Date()
                self.observeWorkInput(lastInputAt: self.idleDetector.latestWorkInput(at: now), now: now)
            }
        }
        eventContinuation.yield(.scheduleIdle)
    }

    private func isWithinWorkWindow(_ schedule: Schedule, at now: Date) -> Bool {
        schedule.id == FlexibleWorkSettings.scheduleID || scheduler.isWithinActiveWindow(schedule, at: now)
    }

    public var canStartBreakNow: Bool { scheduleForBreakNow(at: Date()) != nil }

    private func scheduleForBreakNow(at now: Date) -> Schedule? {
        guard !isPaused, !isSuspended, pomodoro == nil, currentBreak == nil,
              postponedSchedule == nil, !isDeferringBreak, !isStartingBreakEarly,
              let schedule = activeSchedules.first(where: { $0.id == pendingBreakScheduleID }),
              !isCapReached(schedule), isWithinWorkWindow(schedule, at: now)
        else { return nil }
        return schedule
    }

    /// Replaces the armed slot with a user-requested break. The same timer owns the countdown
    /// and buffer, so cancelling either the plan or the timer cannot leave an early break behind.
    public func startBreakNow(now: Date = Date()) {
        guard let target = pendingBreakTarget else { return }
        startBreakNow(target: target, now: now)
    }

    public func startBreakNow(target: UUID, now: Date = Date()) {
        guard pendingBreakTarget == target, let schedule = scheduleForBreakNow(at: now) else { return }
        recordExplicitRestInput(at: now)
        let originalSlot = pendingBreakDate
        let delay = ScheduleDraft.clamped(preferences.breakNowDelaySeconds, to: AppPreferences.breakNowDelayRange)
        let date = max(now.addingTimeInterval(TimeInterval(delay)), launchGuard?.notBefore ?? now)
        breakTimer?.cancel()
        isStartingBreakEarly = true
        clearDeferredRollover()
        pendingBreakDate = date
        eventContinuation.yield(.nextBreakScheduled(date))
        breakTimer = Task {
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            guard self.isWithinWorkWindow(schedule, at: Date()) else {
                self.clearPendingBreak()
                self.scheduleNextBreak()
                return
            }
            // The user is taking this break now. Idle credit and automatic deferrals only
            // decide whether to show a scheduled reminder.
            await self.triggerBreak(for: .schedule(schedule, slot: originalSlot), context: .clear, early: true)
        }
    }

    /// The round targeted by the menu as rendered. A delayed action must use this same ID.
    public var pendingBreakTarget: UUID? {
        guard !isPaused, !isSuspended, pomodoro == nil, currentBreak == nil,
              pendingBreakScheduleID != nil || postponedSchedule != nil else { return nil }
        return ordinaryRound?.id
    }

    public func skipNextBreak(now: Date = Date()) {
        guard let target = pendingBreakTarget else { return }
        skipNextBreak(target: target, now: now)
    }

    public func skipNextBreak(target: UUID, now: Date = Date()) {
        guard pendingBreakTarget == target else { return }
        recordExplicitRestInput(at: now, outcome: .skipped)
        breakTimer?.cancel()
        breakTimer = nil
        if let id = pendingBreakScheduleID {
            cycleIndices[id, default: 0] += 1
        }
        let anchor = skipAnchor(slot: pendingBreakDate, now: now)
        clearPendingBreak()
        dropPostponedSchedule()
        if !systemRest.settling.isEmpty {
            systemRest.discardLaterCopies(of: target)
            systemRest.explicitResumeAt = now
        }
        countSkippedBreak(now: now)
        scheduleNextBreak(now: now, searchFrom: anchor)
    }

    public func skipActiveBreak(now: Date = Date()) {
        guard let event = currentBreak else { return }
        if event.scheduleId != nil, now >= deadline(for: event) { return }
        if isFocusCover(currentSource) {
            endFocusCover(.breakSkipped(event), playCue: false)
            return
        }
        if let scheduleID = event.scheduleId {
            let maxTier = (currentSchedule?.disciplineLevel.enforcementPolicy(preferences: preferences).tiers.count ?? 5) - 1
            escalationTiers[scheduleID, default: 0] = min(escalationTiers[scheduleID, default: 0] + 1, maxTier)
        }
        finishRestPresentation(at: now, evidence: .explicitAction, outcome: .skipped)
        locker.dismissOverlay()
        eventContinuation.yield(.breakSkipped(event))
        countSkippedBreak(now: now)
        let source = currentSource
        let anchor = source?.schedule == nil ? nil : skipAnchor(slot: source?.scheduledSlot ?? event.scheduledAt, now: now)
        currentBreak = nil
        currentSource = nil
        afterBreak(source, now: now, searchFrom: anchor)
    }

    public func escapeActiveBreak(now: Date = Date()) {
        guard let event = currentBreak else { return }
        if isFocusCover(currentSource) {
            endFocusCover(.breakEscaped(event), playCue: false)
            return
        }
        if let scheduleID = event.scheduleId {
            let maxTier = (currentSchedule?.disciplineLevel.enforcementPolicy(preferences: preferences).tiers.count ?? 5) - 1
            escalationTiers[scheduleID, default: 0] = min(escalationTiers[scheduleID, default: 0] + 1, maxTier)
        }
        finishRestPresentation(at: now, evidence: .explicitAction, outcome: .escaped)
        locker.dismissOverlay()
        eventContinuation.yield(.breakEscaped(event))
        updateStatistics(now: now) {
            $0.breaksEscaped += 1
            $0.weeklyEscapeCount += 1
        }
        let source = currentSource
        currentBreak = nil
        currentSource = nil
        // An emergency exit must leave time to change a hostile or accidentally tiny interval.
        afterBreak(source, now: now, searchFrom: now)
    }

    /// Closes the break screen without counting a skip and brings the same break back, at full
    /// length, once camera and microphone have both been free for `postponeReturnDelay`. The
    /// wait ignores the detection preferences: postponing is the user saying they are on a call.
    public func postponeActiveBreak(now: Date = Date()) {
        guard let event = currentBreak, let source = currentSource, activeBreakCanPostpone else { return }
        if source.schedule != nil, now >= deadline(for: event) { return }
        breakTimer?.cancel()
        breakTimer = nil
        finishRestPresentation(at: now, evidence: .explicitAction, outcome: .deferred)
        locker.dismissOverlay()
        currentBreak = nil
        currentSource = nil
        let postponed: BreakSource
        switch source {
        case .schedule(let schedule, let count, let slot):
            let nextCount = count + 1
            postponedSchedule = (schedule, nextCount, slot)
            postponedAt = now
            if count == 0 { postponedWindowEnd = workWindowEnd(for: schedule, at: event.scheduledAt) }
            systemRest.pauses.removeAll { $0.end <= now }
            postponed = .schedule(schedule, postponeCount: nextCount, slot: slot)
        case .external(let request):
            postponedExternal = request
            if pomodoro != nil { pomodoroBreakPostponed = true }
            postponed = source
        }
        eventContinuation.yield(.breakDeferred(.postponed, nextAttempt: Date().addingTimeInterval(deferralPollingInterval)))
        updateStatistics(now: now) { $0.breaksDeferred += 1 }
        startPostponeWait(for: postponed)
    }

    private func startPostponeWait(for source: BreakSource) {
        breakTimer?.cancel()
        postponedClearSince = nil
        // Keeps `refreshDailyRollover` from re-arming over the wait. The pending slot stays nil:
        // `triggerBreak` already advanced the cycle, and a set ID would let a menu skip advance it again.
        isDeferringBreak = true
        breakTimer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(self.deferralPollingInterval))
                guard !Task.isCancelled else { return }
                let context = await self.detector.currentContext()
                guard !Task.isCancelled else { return }
                if context.cameraActive || context.microphoneActive {
                    self.postponedClearSince = nil
                    self.eventContinuation.yield(.breakDeferred(.postponed, nextAttempt: Date().addingTimeInterval(self.deferralPollingInterval)))
                    continue
                }
                let since = self.postponedClearSince ?? Date()
                if self.postponedClearSince == nil {
                    // Lets the menu bar count down to the return instead of sitting at 0:00.
                    self.postponedClearSince = since
                    self.eventContinuation.yield(.nextBreakScheduled(
                        self.postponeReturnDate(since: since), deferralReason: .postponed
                    ))
                }
                // A postponed break carried in from before an unclean exit returns here, not
                // through `scheduleNextBreak`.
                let returnDate = self.postponeReturnDate(since: since)
                if Date() >= returnDate {
                    if source.schedule != nil {
                        if self.roundInteraction != nil { continue }
                        await self.waitForRestInput(at: returnDate)
                        guard !Task.isCancelled else { return }
                        if self.roundInteraction != nil { continue }
                    }
                    self.clearPendingBreak()
                    if source.schedule == nil { self.postponedExternal = nil } else { self.postponedSchedule = nil }
                    self.presentBreak(for: source, context: context, canPostpone: source.schedule != nil)
                    return
                }
            }
        }
    }

    private func postponeReturnDate(since: Date) -> Date {
        let returnAt = since.addingTimeInterval(preferences.postponeReturnDelay)
        if let notBefore = launchGuard?.notBefore { return max(returnAt, notBefore) }
        return returnAt
    }

    private func deadline(for event: BreakEvent) -> Date {
        event.flexibleProgress?.deadline ?? event.scheduledAt.addingTimeInterval(event.duration)
    }

    public func completeActiveBreak(now: Date = Date(), automatically: Bool = false) {
        guard let event = currentBreak, let source = currentSource else { return }
        if let progress = event.flexibleProgress, now < progress.deadline { return }
        if automatically && now < deadline(for: event) { return }
        let ending: RestInterval.Evidence = automatically ? .unknown : .explicitAction
        completeBreak(event: event, source: source, now: now, ending: ending,
                      waitsForInput: automatically && source.schedule != nil)
    }

    /// Keeps the fixed profile current while flexible work or an in-progress break owns the timer.
    public func replaceFixedSchedules(_ schedules: [Schedule], now: Date = Date()) {
        defer { refreshWorkHistory(at: now) }
        for schedule in fixedSchedules {
            if let tracker = repetitionTrackers.removeValue(forKey: schedule.id) {
                dormantRepetitionIndices[schedule.id] = tracker.currentBreakIndex
            }
        }
        fixedSchedules = schedules
        invalidateInterruptedRounds(at: now)
        for schedule in schedules {
            if let rule = schedule.repetitionRule {
                repetitionTrackers[schedule.id] = RepetitionTracker(
                    rule: rule, currentBreakIndex: dormantRepetitionIndices.removeValue(forKey: schedule.id) ?? 0
                )
            }
        }
    }

    public func changeDisciplineLevel(_ level: DisciplineLevel) {
        if usesFlexibleWork {
            preferences.flexibleWork.disciplineLevel = level
        } else {
            for i in fixedSchedules.indices { fixedSchedules[i].disciplineLevel = level }
        }
    }

    public func updatePreferences(_ preferences: AppPreferences, now: Date = Date()) {
        let modeChanged = self.preferences.workScheduleMode != preferences.workScheduleMode
        let rhythmChanged = self.preferences.flexibleWork != preferences.flexibleWork
        self.preferences = preferences
        invalidateInterruptedRounds(at: now)
        if rhythmChanged { updateFlexibleRepetitionRule() }
        if modeChanged {
            flexibleWorkStarted = false
            restoredPendingBreaks.removeAll()
            dormantPendingBreaks.removeAll()
            dropPostponedSchedule()
        }
        guard modeChanged || (usesFlexibleWork && rhythmChanged && postponedSchedule == nil && !isDeferringBreak),
              !isPaused, !hasPendingSystemInterruption, pomodoro == nil, currentBreak == nil else { return }
        scheduleNextBreak(now: now)
    }

    private func updateFlexibleRepetitionRule() {
        let id = FlexibleWorkSettings.scheduleID
        let index = repetitionTrackers[id]?.currentBreakIndex ?? dormantRepetitionIndices[id] ?? 0
        if let rule = flexibleSchedule.repetitionRule {
            repetitionTrackers[id] = RepetitionTracker(rule: rule, currentBreakIndex: index)
            dormantRepetitionIndices.removeValue(forKey: id)
        } else {
            repetitionTrackers.removeValue(forKey: id)
            dormantRepetitionIndices[id] = index
        }
    }

    /// Opens a break no schedule owns. A pending schedule slot is dropped; the schedules arm
    /// afresh once this break ends. Ignored while a break is on screen or when the duration
    /// bounds to zero.
    public func startExternalBreak(_ request: ExternalBreak, now: Date = Date()) {
        guard !hasPendingSystemInterruption, currentBreak == nil,
              BreakSafety.breakDuration(request.duration) > 0 else { return }
        defer { refreshWorkHistory(at: now) }
        breakTimer?.cancel()
        clearPendingBreak()
        breakTimer = Task {
            let context = await self.detector.currentContext()
            guard !Task.isCancelled else { return }
            await self.triggerBreak(for: .external(request), context: context)
        }
    }

    /// Starts a session. A configuration outside the form's ranges falls back to the standard
    /// one: a zero-length phase would loop. Ends an active pause, which shares the timer slot.
    public func startPomodoro(_ configuration: PomodoroConfiguration, level: DisciplineLevel, now: Date = Date()) {
        guard pomodoro == nil, currentBreak == nil else { return }
        suspendForPomodoro(at: now)
        systemRest.invalidateRounds(except: [], at: now)
        if isPaused {
            closePausePeriod(at: now)
            pausedUntil = nil
            eventContinuation.yield(.scheduleResumed(.manual))
        }
        breakTimer?.cancel()
        breakTimer = nil
        clearPendingBreak()
        dropPostponedSchedule()
        flexibleWorkStarted = false
        let configuration = configuration.isWithinBounds ? configuration : .standard
        pomodoroLevel = Self.sessionLevel(level, for: configuration)
        pomodoro = .start(at: now, configuration: configuration)
        systemRest.active?.pomodoroSince = now
        refreshWorkHistory(at: now)
        if isSuspended {
            emitPomodoro()
        } else {
            enterPomodoroPhase()
        }
    }

    /// Ends the session as abandoned; no skip is counted. Refused while its break is on screen:
    /// the overlay's own exits apply there.
    public func stopPomodoro(now: Date = Date()) {
        guard pomodoro != nil, currentBreak == nil else { return }
        breakTimer?.cancel()
        breakTimer = nil
        clearPendingBreak()
        postponedExternal = nil
        endPomodoro(.stopped, now: now)
    }

    /// Picks up a session saved before a relaunch or a coordinator rebuild, caught up as after
    /// a wake. Time the app was not running is not credited as rest. A session outside the
    /// form's ranges is dropped.
    public func restorePomodoro(_ session: PomodoroSession, level: DisciplineLevel, now: Date = Date()) {
        guard pomodoro == nil, currentBreak == nil, var session = session.bounded(now: now) else { return }
        suspendForPomodoro(at: now)
        // Time the app was not running, or a deferral, was not rest: a break opens in full. The
        // saved phase end cannot tell an on-screen break from a waiting one, whose end is stale.
        // A covered focus keeps its wall-clock end: a full restart on every relaunch would keep a
        // crash loop covered.
        if session.phase.isBreak && session.configuration.cover == .breaks {
            session.phaseEnd = now.addingTimeInterval(session.duration(of: session.phase))
        }
        breakTimer?.cancel()
        breakTimer = nil
        clearPendingBreak()
        dropPostponedSchedule()
        flexibleWorkStarted = false
        pomodoroLevel = Self.sessionLevel(level, for: session.configuration)
        pomodoro = session
        refreshWorkHistory(at: now)
        emitPomodoro()
        catchUpPomodoro(awayFrom: now, to: now)
    }

    /// During an open focus, ends it now. A covered focus that is waiting (deferred or
    /// postponed) ends like the cover's own Skip: no skip counted. Any break is skipped: counted
    /// as a skip, the next focus starts.
    public func skipPomodoroPhase() {
        guard let session = pomodoro, currentBreak == nil else { return }
        breakTimer?.cancel()
        breakTimer = nil
        clearPendingBreak()
        if case .focus = session.phase {
            if session.isCovered {
                postponedExternal = nil
                recordPomodoroTally(.focusEnded)
                advancePomodoro()
                return
            }
            breakTimer = Task {
                // A lock or wake in the same turn cancels this before it runs.
                guard !Task.isCancelled else { return }
                await self.endOpenPhase()
            }
            return
        }
        postponedExternal = nil
        countSkippedBreak()
        advancePomodoro()
    }

    // MARK: - Escalation

    /// Nil keeps the default `now` anchor. A slot date is returned when the user has turned off
    /// `resetIntervalOnSkip`, which is what makes a skip cost the time it saved, and when a search
    /// from `now` cannot get past the slot: outside the schedule's hours, or too near their end,
    /// it lands on the same break, and the skip would count while the break stayed.
    private func skipAnchor(slot: Date?, now: Date) -> Date? {
        guard let slot, preferences.resetIntervalOnSkip else { return slot }
        if usesFlexibleWork { return nil }
        guard let schedule = activeSchedules.first(where: { $0.id == pendingBreakScheduleID }),
              let next = scheduler.nextBreakTime(
                for: schedule, after: now, cycleIndex: cycleIndices[schedule.id, default: 0]
              )
        else { return nil }
        return next <= slot ? slot : nil
    }

    private func currentTier(for schedule: Schedule) -> Int {
        guard schedule.progressiveEnforcement else { return 0 }
        let maxTier = schedule.disciplineLevel.enforcementPolicy(preferences: preferences).tiers.count - 1
        return min(escalationTiers[schedule.id, default: 0], maxTier)
    }

    // MARK: - Private

    private func rearm(now: Date = Date()) {
        guard !hasPendingSystemInterruption else { return }
        if let request = postponedExternal {
            startPostponeWait(for: .external(request))
        } else if pomodoro != nil {
            scheduleNextBreak(now: now)
        } else if let postponedSchedule, canResumePostponed(schedule: postponedSchedule.schedule, at: now) {
            startPostponeWait(for: .schedule(
                postponedSchedule.schedule, postponeCount: postponedSchedule.count, slot: postponedSchedule.slot
            ))
        } else {
            if postponedSchedule != nil { dropPostponedSchedule() }
            scheduleNextBreak(now: now)
        }
    }

    /// The pending slot and the deferral flag always end together: whoever concludes a slot
    /// concludes the poll that was waiting on it.
    private func clearPendingBreak() {
        roundInteraction = nil
        clearDeferredRollover()
        finishIdleReturnWithoutCredit()
        if let delayed = returnAfterDue, delayed.roundID == ordinaryRound?.id {
            recordQuietInterval(delayed.observation, until: delayed.at, evidence: .inputEstimate, owner: ordinaryRound)
        }
        returnAfterDue = nil
        pendingBreakScheduleID = nil
        pendingBreakDate = nil
        isDeferringBreak = false
        isStartingBreakEarly = false
        workActivity = nil
        postponedClearSince = nil
    }

    private func isCapReached(_ schedule: Schedule) -> Bool {
        guard let cap = schedule.dailyBreakCap else { return false }
        return (dailyBreakCounts[schedule.id] ?? 0) >= cap
    }

    /// `now` governs both the rollover check and the search for the next break, so an injected
    /// date describes one consistent moment. Without it the rollover here would re-read the real
    /// clock and undo a caller-injected day change, since `resetDailyIfNeeded` fires in both
    /// directions.
    /// `searchFrom` is the moment the next interval is measured from. It differs from `now` only
    /// when `resetIntervalOnSkip` is off, where the skipped slot stays the anchor so a skip
    /// neither buys work time nor pulls the next break closer.
    private func scheduleNextBreak(now: Date = Date(), searchFrom: Date? = nil, keepMinimumLead: Bool = true) {
        defer { refreshWorkHistory(at: now) }
        if pomodoro != nil {
            rolloverIfNeeded(now: now)
            armOpenPhase()
            return
        }
        guard !isPaused, !hasPendingSystemInterruption else { return }
        breakTimer?.cancel()
        breakTimer = nil
        rolloverIfNeeded(now: now)
        clearPendingBreak()
        ordinaryRound = nil
        if let wait = waitingForRestReturn, !activeSchedules.contains(where: { $0.id == wait.scheduleID && $0.isEnabled }) {
            closePendingRestInterval()
            waitingForRestReturn = nil
            onEnforcementStateChanged?()
        }
        if waitingForRestReturn != nil {
            eventContinuation.yield(.scheduleIdle)
            return
        }
        if usesFlexibleWork {
            let schedule = flexibleSchedule
            guard !isCapReached(schedule) else {
                flexibleWorkStarted = false
                endContinuousWorkEpisode()
                eventContinuation.yield(.scheduleIdle)
                return
            }
            guard flexibleWorkStarted else {
                waitForWork(now: now)
                return
            }
            let date = (searchFrom ?? now).addingTimeInterval(schedule.interval(at: cycleIndices[schedule.id, default: 0]))
            armBreak(for: schedule, date: date, now: now, workStartedAt: searchFrom ?? now, isAnchored: searchFrom != nil && keepMinimumLead)
            return
        }

        var earliest: (date: Date, schedule: Schedule)?
        // Carried slots compete with the freshly computed ones instead of overriding them, so a
        // schedule whose interval the user just shortened still wins with its earlier date. A
        // slot already in the past is dropped: it belongs to a gap the coordinator sat out --
        // every schedule disabled, then re-enabled -- and re-arming it would fire on the spot.
        let restored = restoredPendingBreaks
        restoredPendingBreaks = [:]
        for (id, date) in restored where date > now {
            guard let schedule = activeSchedules.first(where: { $0.id == id && $0.isEnabled }) else {
                dormantPendingBreaks[id] = date
                continue
            }
            if !isCapReached(schedule), earliest == nil || date < earliest!.date {
                earliest = (date, schedule)
            }
        }
        for schedule in activeSchedules where schedule.isEnabled {
            if isCapReached(schedule) { continue }
            if let next = scheduler.nextBreakTime(for: schedule, after: searchFrom ?? now,
                                                  cycleIndex: cycleIndices[schedule.id, default: 0]) {
                if earliest == nil || next < earliest!.date {
                    earliest = (next, schedule)
                }
            }
        }

        guard let target = earliest else {
            endContinuousWorkEpisode()
            eventContinuation.yield(.scheduleIdle)
            return
        }
        let interval = target.schedule.interval(at: cycleIndices[target.schedule.id, default: 0])
        let inferredStart = target.date - interval
        let workStartedAt = restored[target.schedule.id] == target.date ? inferredStart : max(searchFrom ?? now, inferredStart)
        armBreak(for: target.schedule, date: target.date, now: now, workStartedAt: workStartedAt,
                 isAnchored: searchFrom != nil && keepMinimumLead)
    }

    private func armBreak(for schedule: Schedule, date: Date, now: Date, workStartedAt: Date, isAnchored: Bool) {
        // An anchored slot can already have gone by; a break must never open right on top of the
        // skip that scheduled it. The unanchored path keeps its exact slot, short ones included.
        var fireDate = isAnchored ? max(date, now.addingTimeInterval(Self.minimumLeadTime)) : date
        if let launchGuard { fireDate = max(fireDate, launchGuard.notBefore) }
        pendingBreakScheduleID = schedule.id
        pendingBreakDate = fireDate
        ordinaryRound = ScheduledRestRound(scheduleID: schedule.id, dueAt: fireDate,
                                            workStartedAt: workStartedAt, target: currentBreakDuration(for: schedule))
        eventContinuation.yield(.nextBreakScheduled(fireDate))

        breakTimer = Task {
            let untilCue = fireDate.timeIntervalSince(Date()) - self.cueLead
            if untilCue > 0 {
                try? await Task.sleep(for: .seconds(untilCue))
                guard !Task.isCancelled else { return }
                await self.playApproachingCue()
                guard !Task.isCancelled else { return }
            }
            let delay = fireDate.timeIntervalSince(Date())
            let leadTime: TimeInterval = schedule.id == FlexibleWorkSettings.scheduleID ? 0 : 3
            let earlyDelay = max(0, delay - leadTime)
            if earlyDelay > 0 { try? await Task.sleep(for: .seconds(earlyDelay)) }
            guard !Task.isCancelled else { return }
            let context = await self.detector.currentContext()
            let remaining = fireDate.timeIntervalSince(Date())
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            guard !Task.isCancelled else { return }
            await self.waitForRestInput(at: fireDate)
            guard !Task.isCancelled else { return }
            await self.scheduledBreakDue(at: fireDate, context: context)
        }
        beginContinuousWorkEpisodeIfNeeded(at: now)
    }

    /// The preference is read here, not when the timer is armed: `updatePreferences` does not
    /// re-arm it. A cue for a break that will defer, or for someone who is away, would be a false alarm.
    private func playApproachingCue() async {
        guard preferences.soundBeforeBreak else { return }
        let context = await detector.currentContext()
        guard !Task.isCancelled, shouldDefer(context: context) == nil, context.idleDuration < cueLead else { return }
        eventContinuation.yield(.breakCue(.approaching))
    }

    func scheduledBreakDue(at date: Date, context: DetectionContext, processingAt now: Date = Date()) async {
        guard !hasPendingSystemInterruption, pendingBreakDate == date, let round = ordinaryRound else { return }
        let lastReturnAt = now + RestInputMonitor.maximumVerdictDelay
        while round.scheduleID == FlexibleWorkSettings.scheduleID, preferences.idleDetectionEnabled,
              ordinaryRound?.id == round.id, returnAfterDue == nil, let observation = restObservation,
              let candidate = observation.candidate, candidate.at > date, candidate.at <= lastReturnAt,
              eligibleQuietTime(since: observation.quietSince, until: candidate.at, round: round,
                                schedule: flexibleSchedule) >= max(round.target, Self.minimumIdleCredit) {
            let remaining = candidate.expiresAt.timeIntervalSinceNow
            guard remaining > 0 else { break }
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            onRestInputBoundary?()
        }
        if let task = idleReturnTask { await task.value }
        guard !Task.isCancelled, pendingBreakDate == date, ordinaryRound?.id == round.id,
              deferredRollover == nil,
              let schedule = activeSchedules.first(where: { $0.id == round.scheduleID }) else { return }
        if roundInteraction?.roundID == round.id {
            roundInteraction?.reminder = .init(dueAt: date, processingAt: now)
            return
        }
        await triggerBreak(for: .schedule(schedule, slot: date), context: context, dueAt: date, processingAt: now)
    }

    private func triggerBreak(for source: BreakSource, context: DetectionContext,
                              dueAt: Date? = nil, early: Bool = false, processingAt now: Date = Date()) async {
        guard !isSuspended, systemRest.settling.isEmpty || source.schedule == nil else { return }
        defer { refreshWorkHistory(at: now) }
        let effectiveAt = dueAt ?? now
        let schedule = source.schedule
        let wasDeferring = isDeferringBreak
        let delayedReturn = ordinaryRound.flatMap { round in
            self.returnAfterDue.flatMap { $0.roundID == round.id && dueAt != nil ? $0 : nil }
        }
        returnAfterDue = nil
        clearPendingBreak()
        rolloverIfNeeded(now: now)

        let duration = breakDuration(for: source)
        let requiredCredit = max(duration, Self.minimumIdleCredit)
        let credit: (seconds: TimeInterval, at: Date)
        if !early, let schedule, let round = ordinaryRound {
            credit = scheduledIdleCredit(for: round, schedule: schedule, at: effectiveAt,
                quietSince: delayedReturn?.observation.quietSince ?? restObservation?.quietSince,
                firstInput: schedule.id == FlexibleWorkSettings.scheduleID ? delayedReturn?.earliest : nil)
        } else if !early, schedule == nil, preferences.idleDetectionEnabled, !isFocusCover(source),
                  context.idleDuration >= Self.minimumIdleCredit {
            credit = (context.idleDuration, effectiveAt)
        } else {
            credit = (0, effectiveAt)
        }
        if let schedule, let round = ordinaryRound, !canSettle(round, schedule: schedule, at: credit.at) {
            scheduleNextBreak(now: now)
            return
        }
        let fullCredit = credit.seconds >= requiredCredit
        if schedule != nil {
            sawSharingDeferral = (wasDeferring && sawSharingDeferral) ||
                (context.screenSharingActive && preferences.screenSharingDetectionEnabled)
        }

        if let deferral = shouldDefer(context: context), schedule != nil || !fullCredit {
            pendingBreakScheduleID = schedule?.id
            pendingBreakDate = dueAt ?? ordinaryRound?.dueAt ?? now
            isDeferringBreak = true
            if let delayedReturn {
                recordQuietInterval(delayedReturn.observation, until: delayedReturn.at, evidence: .inputEstimate,
                                    owner: ordinaryRound)
            }
            eventContinuation.yield(.breakDeferred(deferral, nextAttempt: now.addingTimeInterval(deferralPollingInterval)))
            updateStatistics(now: now) { $0.breaksDeferred += 1 }
            breakTimer = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(self.deferralPollingInterval))
                    guard !Task.isCancelled else { return }
                    let freshContext = await self.detector.currentContext()
                    guard !Task.isCancelled else { return }
                    if schedule != nil {
                        self.sawSharingDeferral = self.sawSharingDeferral ||
                            (freshContext.screenSharingActive && self.preferences.screenSharingDetectionEnabled)
                    }
                    if let reason = self.shouldDefer(context: freshContext) {
                        self.eventContinuation.yield(.breakDeferred(reason, nextAttempt: Date().addingTimeInterval(self.deferralPollingInterval)))
                        continue
                    }
                    if schedule != nil, self.roundInteraction != nil { continue }
                    let skip = schedule == nil
                        ? self.shouldSkipAfterDeferral(reason: deferral)
                        : self.sawSharingDeferral && self.preferences.screenSharingPostDeferral == .skipBreak
                    if skip {
                        if schedule != nil {
                            await self.waitForRestInput(at: Date())
                            guard !Task.isCancelled else { return }
                            if self.roundInteraction != nil { continue }
                        }
                        if let schedule { self.cycleIndices[schedule.id, default: 0] += 1 }
                        self.clearPendingBreak()
                        if self.isFocusCover(source) { self.recordPomodoroTally(.focusEnded) }
                        self.afterBreak(source)
                    } else {
                        await self.triggerBreak(for: source, context: freshContext)
                    }
                    return
                }
            }
            return
        }

        if fullCredit {
            if let schedule, let round = ordinaryRound {
                if schedule.id == FlexibleWorkSettings.scheduleID, delayedReturn == nil {
                    advanceScheduledBreak(for: schedule)
                    presentBreak(for: source, context: context, canPostpone: false, idleCredit: credit.seconds)
                } else {
                    settleIdleRound(round, schedule: schedule, at: credit.at, returnAt: delayedReturn?.at,
                                    observation: delayedReturn?.observation ?? restObservation)
                }
            } else if schedule == nil {
                let idleEvent = BreakEvent(scheduledAt: now, duration: duration, level: level(of: source), scheduleId: nil)
                eventContinuation.yield(.breakCompleted(idleEvent))
                countCompletedBreak(now: now, pomodoroDuration: configuredPomodoroRestDuration)
                afterBreak(source, now: now)
            }
            return
        }

        if let delayedReturn {
            recordQuietInterval(delayedReturn.observation, until: delayedReturn.at, evidence: .inputEstimate,
                                    owner: ordinaryRound)
        }
        if let schedule { advanceScheduledBreak(for: schedule) }
        presentBreak(for: source, context: context, canPostpone: true, idleCredit: credit.seconds)
    }

    private func scheduledIdleCredit(for round: ScheduledRestRound, schedule: Schedule, at date: Date,
                                     quietSince: Date?, firstInput: Date?) -> (seconds: TimeInterval, at: Date) {
        guard preferences.idleDetectionEnabled, let quietSince else { return (0, date) }
        let credit = eligibleQuietTime(since: quietSince, until: date, round: round, schedule: schedule)
        let requiredCredit = max(round.target, Self.minimumIdleCredit)
        if credit < requiredCredit, let firstInput {
            let afterDue = eligibleQuietTime(since: quietSince, until: firstInput, round: round, schedule: schedule)
            if afterDue >= requiredCredit { return (afterDue, firstInput) }
        }
        return (credit >= Self.minimumIdleCredit ? credit : 0, date)
    }

    private func advanceScheduledBreak(for schedule: Schedule) {
        dailyBreakCounts[schedule.id, default: 0] += 1
        cycleIndices[schedule.id, default: 0] += 1
    }

    /// Shows a break without counting it. A postponed break returns through here, so the daily
    /// count and the cycle advance only once, in `triggerBreak`.
    private func presentBreak(for source: BreakSource, context: DetectionContext, canPostpone: Bool,
                              idleCredit: TimeInterval = 0) {
        var effectiveLevel = level(of: source)
        if let reduction = shouldReduce(context: context) {
            effectiveLevel = reduction
        }

        let schedule = source.schedule
        let duration = breakDuration(for: source)
        let startedAt = Date()
        let flexibleProgress = schedule?.id == FlexibleWorkSettings.scheduleID
            ? FlexibleBreakProgress(targetDuration: duration, idleCredit: idleCredit, startedAt: startedAt) : nil
        let creditedInFull = idleCredit > 0 && flexibleProgress?.remainingDuration == 0
        // A focus cover is work time away from the Mac, not a stretch.
        let exercise = creditedInFull || isFocusCover(source) ? nil : exercises.randomElement()
        // External breaks use the level's base tier and never move a schedule's escalation.
        var tier = schedule.map(currentTier(for:)) ?? 0
        var overlayPreferences = preferences
        if let launchGuard {
            effectiveLevel = launchGuard.level
            tier = 0
            // The day's skips may be gone; this break keeps its Skip whatever the count.
            overlayPreferences.gentleDailySkipLimit = .max
            self.launchGuard = nil
        }
        let breakEvent = BreakEvent(
            scheduledAt: startedAt, duration: duration,
            level: effectiveLevel, scheduleId: schedule?.id, flexibleProgress: flexibleProgress
        )
        let canPostpone = canPostpone && !(schedule == nil && pomodoroBreakPostponed)
        if let schedule {
            let earliest = startedAt.addingTimeInterval(-Self.fullscreenLookback)
            var observation = source.postponeCount == 0 ? restObservation : nil
            let start = observation.map { min(startedAt, max(earliest, $0.quietSince)) } ?? startedAt
            observation?.quietSince = start
            restPresentation = RestPresentation(start: start, shownAt: startedAt, scheduleID: schedule.id,
                lockPrefix: start < startedAt ? ScreenLockRestPrefix(observation: observation) : nil)
        }
        currentBreak = breakEvent
        currentSource = source
        activeBreakCanPostpone = canPostpone

        var chip: PomodoroChip?
        if case .external(let request) = source {
            chip = request.chip
            // The covered phase runs from its overlay, not from the previous phase's end: a
            // deferral or a postpone must not eat into it.
            if var session = pomodoro, session.isCovered {
                session.phaseEnd = Date().addingTimeInterval(duration)
                pomodoro = session
                emitPomodoro()
            }
        }

        eventContinuation.yield(.breakStarted(breakEvent))
        locker.showOverlay(level: effectiveLevel, duration: flexibleProgress?.remainingDuration ?? duration,
                           exercise: exercise, preferences: overlayPreferences,
                           statistics: statistics, escalationTier: tier,
                           nextIntervalLabel: schedule.flatMap(nextIntervalLabel(for:)),
                           canPostpone: canPostpone, pomodoroChip: chip,
                           waitsForReturn: schedule.map {
                               $0.id == FlexibleWorkSettings.scheduleID || preferences.waitForBreakReturn
                           } ?? false,
                           isScheduledBreak: schedule != nil, flexibleProgress: flexibleProgress)
    }

    /// The cycle index was already advanced when this break triggered, so it points at the
    /// upcoming work block.
    private func nextIntervalLabel(for schedule: Schedule) -> String? {
        guard let cycle = schedule.intervalCycle, !cycle.isEmpty else { return nil }
        return cycle[cycleIndices[schedule.id, default: 0] % cycle.count].label
    }

    private func level(of source: BreakSource) -> DisciplineLevel {
        switch source {
        case .schedule(let schedule, _, _): schedule.disciplineLevel
        case .external(let request): request.level
        }
    }

    private func breakDuration(for source: BreakSource) -> TimeInterval {
        switch source {
        case .schedule(let schedule, _, _):
            ordinaryRound.flatMap { $0.scheduleID == schedule.id ? $0.target : nil } ?? currentBreakDuration(for: schedule)
        case .external(let request): BreakSafety.breakDuration(request.duration)
        }
    }

    private func currentBreakDuration(for schedule: Schedule) -> TimeInterval {
        if let tracker = repetitionTrackers[schedule.id] {
            return BreakSafety.breakDuration(tracker.currentDuration)
        }
        return BreakSafety.breakDuration(schedule.breakDuration)
    }

    private func shouldDefer(context: DetectionContext) -> DeferralReason? {
        if context.cameraActive && preferences.cameraDetection == .deferBreak { return .cameraActive }
        if context.microphoneActive && preferences.microphoneDetection == .deferBreak { return .microphoneActive }
        if context.calendarEventActive && preferences.calendarDetectionEnabled { return .calendarEvent }
        if context.screenSharingActive && preferences.screenSharingDetectionEnabled { return .screenSharing }
        return nil
    }

    private func shouldSkipAfterDeferral(reason: DeferralReason) -> Bool {
        reason == .screenSharing && preferences.screenSharingPostDeferral == .skipBreak
    }

    private func shouldReduce(context: DetectionContext) -> DisciplineLevel? {
        if context.cameraActive && preferences.cameraDetection == .reduceToGentle { return .gentle }
        if context.microphoneActive && preferences.microphoneDetection == .reduceToGentle { return .gentle }
        return nil
    }

    private func completeBreak(event: BreakEvent, source: BreakSource, now: Date,
                               ending: RestInterval.Evidence, waitsForInput: Bool) {
        if isFocusCover(source) {
            endFocusCover(.breakCompleted(event), playCue: true)
            return
        }
        if let schedule = source.schedule {
            recordScheduleCompletion(schedule)
        }
        let watchesTail = waitsForInput && ending == .unknown && restObservation != nil
        let interval = finishRestPresentation(at: now, evidence: ending,
                                              outcome: .completed, keepForTail: watchesTail)
        locker.dismissOverlay()
        eventContinuation.yield(.breakCompleted(event))
        if preferences.soundAfterBreak { eventContinuation.yield(.breakCue(.ended)) }
        countCompletedBreak(now: now, pomodoroDuration: configuredPomodoroRestDuration)
        currentBreak = nil
        currentSource = nil
        if waitsForInput, let round = ordinaryRound {
            beginWaitingForRestReturn(round, completedAt: now, pendingInterval: watchesTail ? interval : nil)
        } else {
            afterBreak(source, now: now)
        }
    }

    private func countSkippedBreak(now: Date = Date()) {
        updateStatistics(now: now) {
            $0.breaksSkipped += 1
            $0.currentStreak = 0
        }
    }

    /// The one place a completed break is counted: Done, idle credit and time away all end here.
    private func countCompletedBreak(now: Date = Date(), pomodoroDuration: TimeInterval? = nil) {
        endContinuousWorkEpisode()
        updateStatistics(now: now) {
            $0.breaksCompleted += 1
            $0.currentStreak += 1
            if let pomodoroDuration {
                $0.pomodoroBreakSeconds = ($0.pomodoroBreakSeconds ?? 0) + pomodoroDuration
            }
        }
    }

    private func recordScheduleCompletion(_ schedule: Schedule) {
        endContinuousWorkEpisode()
        escalationTiers[schedule.id] = 0
        if var tracker = repetitionTrackers[schedule.id] {
            tracker.recordBreak()
            repetitionTrackers[schedule.id] = tracker
        } else if let rule = schedule.repetitionRule {
            var tracker = RepetitionTracker(rule: rule, currentBreakIndex: dormantRepetitionIndices[schedule.id] ?? 0)
            tracker.recordBreak()
            dormantRepetitionIndices[schedule.id] = tracker.currentBreakIndex
        }
    }

    private func afterBreak(_ source: BreakSource?, now: Date = Date(), searchFrom: Date? = nil) {
        if source?.schedule == nil, pomodoro?.isCovered == true {
            advancePomodoro()
        } else {
            let fromPreviousMode = source?.schedule.map {
                ($0.id == FlexibleWorkSettings.scheduleID) != usesFlexibleWork
            } ?? false
            scheduleNextBreak(now: now, searchFrom: fromPreviousMode ? nil : searchFrom)
        }
    }

    // MARK: - Pomodoro

    private enum PomodoroTally { case focusEnded, finished, stopped }

    /// The one place a session's tallies are counted, through `updateStatistics` like every
    /// break, so the day's record gets them. Called before `pomodoro` moves on.
    private func recordPomodoroTally(_ tally: PomodoroTally, now: Date = Date()) {
        let focusRan = pomodoro?.focusElapsed(at: now) ?? 0
        updateStatistics(now: now) { stats in
            var tallies = stats.pomodoroTallies ?? PomodoroTallies()
            switch tally {
            case .focusEnded:
                tallies.focusSeconds += focusRan
                tallies.rounds += 1
            case .finished: tallies.sessionsFinished += 1
            case .stopped: tallies.sessionsAbandoned += 1
            }
            stats.pomodoroTallies = tallies
        }
    }

    private func emitPomodoro() {
        eventContinuation.yield(.pomodoroChanged(pomodoro.map { PomodoroStatus(session: $0, level: pomodoroLevel) }))
    }

    private func pomodoroBreak(duration: TimeInterval) -> ExternalBreak {
        let chip = pomodoro.flatMap { PomodoroStatus(session: $0, level: pomodoroLevel).chip }
        return ExternalBreak(duration: duration, level: pomodoroLevel, chip: chip)
    }

    /// In cover mode Strict falls to Firm (S103): a focus cover runs up to an hour.
    private static func sessionLevel(_ level: DisciplineLevel, for configuration: PomodoroConfiguration) -> DisciplineLevel {
        configuration.cover == .focus && level == .strict ? .firm : level
    }

    /// A session's focus on screen. Its exits end the focus: no skip, escape or break is counted.
    private func isFocusCover(_ source: BreakSource?) -> Bool {
        guard case .external = source, let session = pomodoro, session.isCovered, case .focus = session.phase else { return false }
        return true
    }

    private func endFocusCover(_ event: CoordinatorEvent, playCue: Bool) {
        locker.dismissOverlay()
        // The app clears its break state on this; the counters are not touched.
        eventContinuation.yield(event)
        if playCue && preferences.soundAfterBreak { eventContinuation.yield(.breakCue(.ended)) }
        currentBreak = nil
        currentSource = nil
        recordPomodoroTally(.focusEnded)
        advancePomodoro()
    }

    /// Emits the session and starts its phase: a covered phase opens the overlay, an open one arms
    /// its timer. The overlay opens from `breakTimer`, so a lock in the same turn cancels it.
    private func enterPomodoroPhase() {
        guard let session = pomodoro else { return }
        emitPomodoro()
        guard session.isCovered else {
            armOpenPhase()
            return
        }
        breakTimer?.cancel()
        clearPendingBreak()
        breakTimer = Task { await self.openPomodoroBreak(duration: session.duration(of: session.phase)) }
    }

    /// Arms the timer of the open phase. Does nothing in a covered phase, which the overlay, a
    /// deferral, a postpone or a return from sleep drives.
    private func armOpenPhase() {
        guard let session = pomodoro, !session.isCovered else { return }
        breakTimer?.cancel()
        clearPendingBreak()
        let end = session.phaseEnd
        eventContinuation.yield(.nextBreakScheduled(end))
        breakTimer = Task {
            let delay = end.timeIntervalSince(Date())
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            await self.endOpenPhase()
        }
    }

    /// The open phase ran its time. A focus moves to the break it covers; in cover mode an open
    /// break counts as a completed break (S100 streak) and the next focus covers.
    private func endOpenPhase() async {
        guard let session = pomodoro, !session.isCovered else { return }
        guard case .focus = session.phase else {
            eventContinuation.yield(.breakCompleted(BreakEvent(
                scheduledAt: Date(), duration: session.duration(of: session.phase), level: pomodoroLevel, scheduleId: nil
            )))
            countCompletedBreak(pomodoroDuration: session.duration(of: session.phase))
            advancePomodoro()
            return
        }
        guard let onBreak = session.next(at: Date()) else { return }
        recordPomodoroTally(.focusEnded)
        pomodoro = onBreak
        emitPomodoro()
        await openPomodoroBreak(duration: onBreak.duration(of: onBreak.phase))
    }

    /// Opens the session's covered phase through the external entry, after a fresh context read.
    /// After an unclean exit it first waits out the launch guard, inside the `breakTimer` that
    /// called it, so lock, sleep, Stop and Skip phase cancel the wait as they cancel the phase.
    private func openPomodoroBreak(duration: TimeInterval) async {
        if let notBefore = launchGuard?.notBefore, notBefore > Date() {
            eventContinuation.yield(.nextBreakScheduled(notBefore))
            try? await Task.sleep(for: .seconds(notBefore.timeIntervalSinceNow))
            guard !Task.isCancelled else { return }
        }
        let request = pomodoroBreak(duration: duration)
        let context = await detector.currentContext()
        guard !Task.isCancelled, pomodoro?.isCovered == true else { return }
        await triggerBreak(for: .external(request), context: context)
    }

    /// Applies time away (S84). A break the time covered counts once, here, with no overlay;
    /// only a break left partly owed opens, through the external entry.
    private func catchUpPomodoro(awayFrom: Date, to now: Date) {
        // A session does not outlive its day (S84): away past midnight ends it as a relaunch does.
        if let stale = pomodoro, !Calendar.current.isDate(awayFrom, inSameDayAs: now) {
            dropPomodoro(stale, now: now)
            return
        }
        guard let session = pomodoro?.bounded(now: now) else {
            if pomodoro != nil { endPomodoro(.stopped) }
            return
        }
        pomodoro = session
        breakTimer?.cancel()
        breakTimer = nil
        clearPendingBreak()
        switch session.catchUp(awayFrom: awayFrom, to: now) {
        case .unchanged:
            guard session.isCovered else {
                emitPomodoro()
                armOpenPhase()
                return
            }
            if let request = postponedExternal {
                startPostponeWait(for: .external(request))
            } else {
                let remaining = session.phaseEnd.timeIntervalSince(now)
                breakTimer = Task { await self.openPomodoroBreak(duration: remaining) }
            }
        case .creditedBreaks(_, let next):
            if case .focus = session.phase { recordPomodoroTally(.focusEnded, now: now) }
            postponedExternal = nil
            pomodoroBreakPostponed = false
            // In cover mode the time away covered a focus, not a break: the open break starts now.
            if session.configuration.cover == .breaks {
                let credited = session.phase.isBreak ? session.phase : (session.next(at: now)?.phase ?? .longBreak)
                eventContinuation.yield(.breakCompleted(BreakEvent(
                    scheduledAt: now, duration: session.duration(of: credited), level: pomodoroLevel, scheduleId: nil
                )))
                countCompletedBreak(now: now, pomodoroDuration: session.duration(of: credited))
            }
            if let next {
                pomodoro = next
                enterPomodoroPhase()
            } else {
                endPomodoro(.finished, now: now)
            }
        case .openBreak(let remaining, let next):
            recordPomodoroTally(.focusEnded, now: now)
            pomodoro = next
            emitPomodoro()
            breakTimer = Task { await self.openPomodoroBreak(duration: remaining) }
        case .coverDelayed(let delayed):
            pomodoro = delayed
            emitPomodoro()
            armOpenPhase()
        }
    }

    /// After a session break: the next focus, or the end of the session after the long break.
    private func advancePomodoro() {
        guard let session = pomodoro else { return }
        pomodoroBreakPostponed = false
        if let next = session.next(at: Date()) {
            pomodoro = next
            enterPomodoroPhase()
        } else {
            endPomodoro(.finished)
        }
    }

    /// Ends a session the app records as abandoned on its own day; nothing is tallied today.
    private func dropPomodoro(_ session: PomodoroSession, now: Date) {
        breakTimer?.cancel()
        breakTimer = nil
        clearPendingBreak()
        postponedExternal = nil
        pomodoro = nil
        pomodoroBreakPostponed = false
        eventContinuation.yield(.pomodoroDropped(session))
        emitPomodoro()
        beginInputCoverage(at: now)
        beginRestObservation(at: now)
        rearm(now: now)
    }

    /// A schedule break postponed before a session is replaced by the session's breaks.
    private func dropPostponedSchedule() {
        postponedSchedule = nil
        dormantPostponedSchedule = nil
        postponedAt = nil
        postponedWindowEnd = nil
    }

    /// The schedules start a fresh interval from here, as after a wake (S88).
    private func endPomodoro(_ tally: PomodoroTally, now: Date = Date()) {
        if let start = systemRest.active?.pomodoroSince, start < now {
            systemRest.active?.pomodoroPeriods.append(DateInterval(start: start, end: now))
        }
        systemRest.active?.pomodoroSince = nil
        recordPomodoroTally(tally, now: now)
        pomodoro = nil
        pomodoroBreakPostponed = false
        emitPomodoro()
        beginInputCoverage(at: now)
        beginRestObservation(at: now)
        rearm(now: now)
    }
}

extension BreakCoordinator {
    public func deskPresence(at date: Date = Date()) -> DeskPresence {
        presence.inference(at: date)
    }

    public func confirmDeskAbsence(at date: Date = Date()) {
        presence.record(.away(confirmedAt: date))
    }

    /// Keep the displayed round eligible for an explicit action for the lifetime of the control's press.
    public func beginRoundInteraction(target: UUID, at pressedAt: Date) -> UUID? {
        guard pendingBreakTarget == target, roundInteraction == nil else { return nil }
        let interaction = RestRoundInteraction(roundID: target, pressedAt: pressedAt)
        roundInteraction = interaction
        return interaction.id
    }

    public func finishRoundInteraction(_ id: UUID) {
        guard let interaction = roundInteraction, interaction.id == id else { return }
        roundInteraction = nil
        settleProposedIdleReturn(roundID: interaction.roundID)
        if deferredRollover != nil {
            resumeDeferredRollover()
            return
        }
        guard let reminder = interaction.reminder, ordinaryRound?.id == interaction.roundID,
              pendingBreakDate == reminder.dueAt, !isStartingBreakEarly else { return }
        breakTimer = Task { [weak self] in
            guard let self else { return }
            await self.waitForRestInput(at: reminder.dueAt)
            guard !Task.isCancelled, self.ordinaryRound?.id == interaction.roundID else { return }
            let context = await self.detector.currentContext()
            guard !Task.isCancelled, self.ordinaryRound?.id == interaction.roundID else { return }
            await self.scheduledBreakDue(at: reminder.dueAt, context: context,
                                         processingAt: max(reminder.processingAt, Date()))
        }
    }

    public func observeRestInput(_ event: RestInputEvent) {
        restObserverConfigured = true
        defer { resumeDeferredRollover() }
        observeDeferredExplicitRestLog(event)
        let waitingOnSystemRest = observeSystemRestInput(event)
        if let shownAt = restPresentation?.shownAt {
            restPresentation?.lockPrefix?.observe(event, through: shownAt)
        }
        switch event {
        case .available(let at):
            guard !inputMonitoringAvailable else { return }
            inputMonitoringAvailable = true
            finishInputGap(at: at)
            beginRestObservation(at: at)
        case .unavailable(let at):
            inputMonitoringAvailable = false
            if let historyStart = inputCoverageBeganAt {
                beginInputGap(at: max(historyStart, at))
            }
            presence.invalidateInput(through: at)
            interruptRestObservation(at: at)
        case .candidate(let at, let expiresAt):
            guard let observation = restObservation, at >= observation.quietSince,
                  observation.candidate.map({ at < $0.at }) ?? true else { return }
            restObservation?.candidate = RestReturnCandidate(at: at, expiresAt: expiresAt)
        case .rejected(let at):
            if restObservation?.candidate?.at == at { restObservation?.candidate = nil }
        case .returned(let at):
            if inputMonitoringAvailable, !isSuspended { presence.record(.present(at: at, evidence: .localInput)) }
            if !waitingOnSystemRest { observeRestReturn(earliest: at, latest: at) }
        case .estimatedReturn(let earliest, let latest):
            if inputMonitoringAvailable, !isSuspended, earliest <= latest {
                presence.record(.present(at: latest, evidence: .localInput))
            }
            if !waitingOnSystemRest { observeRestReturn(earliest: earliest, latest: latest) }
        }
    }

    private func deferRestRollover(now: Date, dayStart: Date, waitsForDelivery: Bool) {
        clearDeferredRollover()
        deferredRollover = DeferredRestRollover(date: now, dayStart: dayStart, waitsForDelivery: waitsForDelivery)
        guard waitsForDelivery else { return }
        // An input just before midnight may arrive after the daily timer, especially via HID polling.
        let delay = max(0, (dayStart + RestInputMonitor.maximumDeliveryDelay).timeIntervalSince(now))
        rolloverDeliveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.onRestInputBoundary?()
            guard !Task.isCancelled else { return }
            self.deferredRollover?.waitsForDelivery = false
            self.resumeDeferredRollover()
        }
    }

    private func clearDeferredRollover() {
        rolloverDeliveryTask?.cancel()
        rolloverDeliveryTask = nil
        deferredRollover = nil
    }

    private func resumeDeferredRollover() {
        guard let rollover = deferredRollover, !rollover.waitsForDelivery,
              restObservation?.candidate.map({ $0.at < rollover.dayStart }) != true,
              idleReturnProposal == nil, roundInteraction == nil else { return }
        scheduleNextBreak(now: rollover.date)
    }

    private func beginRestObservation(at date: Date) {
        guard inputMonitoringAvailable, !isSuspended, pomodoro == nil else { return }
        replaceRestObservation(with: RestObservation(quietSince: date), at: date)
    }

    private func replaceRestObservation(with observation: RestObservation?, at date: Date) {
        if let previous = restObservation {
            rememberRestBoundary(at: previous.quietSince, observation: previous)
        }
        if observation == nil {
            rememberRestBoundary(at: date, observation: nil)
        }
        let horizon = date - RestInputMonitor.maximumVerdictDelay
        if let anchor = recentRestBoundaries.lastIndex(where: { $0.at <= horizon }), anchor > 0 {
            recentRestBoundaries.removeFirst(anchor)
        }
        restObservation = observation
    }

    private func rememberRestBoundary(at date: Date, observation: RestObservation?) {
        let index = recentRestBoundaries.firstIndex { $0.at > date } ?? recentRestBoundaries.endIndex
        recentRestBoundaries.insert(.init(at: date, observation: observation), at: index)
    }

    private func restObservation(at date: Date) -> RestObservation? {
        if let restObservation, restObservation.quietSince <= date { return restObservation }
        return recentRestBoundaries.last(where: { $0.at <= date })?.observation
    }

    private func interruptRestObservation(at date: Date) {
        if let log = deferredExplicitRestLog, date < log.cutoff {
            deferredExplicitRestLog?.interruptedAt = min(date, log.interruptedAt ?? date)
        }
        if let proposal = idleReturnProposal {
            if date <= proposal.at {
                clearIdleReturnProposal()
                recordQuietInterval(proposal.observation, until: date, evidence: .interruption, owner: proposal.round)
            }
        } else if waitingForRestReturn != nil {
            closePendingRestInterval()
        } else if let delayed = returnAfterDue {
            if date <= delayed.at {
                returnAfterDue = nil
                recordQuietInterval(delayed.observation, until: date, evidence: .interruption, owner: ordinaryRound)
            }
        } else if restPresentation == nil, let observation = restObservation {
            recordQuietInterval(observation, until: min(date, observation.candidate?.at ?? date), evidence: .interruption)
        }
        replaceRestObservation(with: nil, at: date)
    }

    private func waitForRestInput(at boundary: Date) async {
        guard restObserverConfigured else { return }
        let grace = boundary.addingTimeInterval(RestInputMonitor.maximumDeliveryDelay).timeIntervalSinceNow
        if grace > 0 { try? await Task.sleep(for: .seconds(grace)) }
        guard !Task.isCancelled else { return }
        onRestInputBoundary?()
        while !Task.isCancelled,
              let candidate = restObservation?.candidate, candidate.at <= boundary {
            let remaining = candidate.expiresAt.timeIntervalSinceNow
            guard remaining > 0 else { return }
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            onRestInputBoundary?()
        }
    }

    private func suspendForPomodoro(at date: Date) {
        endContinuousWorkEpisode()
        finishInputCoverage(at: date)
        interruptRestObservation(at: date)
        if waitingForRestReturn != nil {
            waitingForRestReturn = nil
            onEnforcementStateChanged?()
        }
    }

    private func observeRestReturn(earliest: Date, latest: Date) {
        guard let observation = restObservation, latest >= earliest, !isSuspended, pomodoro == nil else { return }
        if earliest < observation.quietSince {
            if restObservation(at: earliest) != nil {
                rememberRestBoundary(at: earliest, observation: RestObservation(quietSince: latest))
            }
            return
        }
        if let pending = observation.candidate, pending.at > earliest { return }
        if waitingForRestReturn != nil {
            _ = acceptRestReturn(earliest: earliest, latest: latest)
            return
        }
        if currentBreak != nil {
            beginRestObservation(at: latest)
            return
        }
        defer { beginRestObservation(at: latest) }
        guard idleReturnProposal == nil else { return }
        if let rollover = deferredRollover, earliest >= rollover.dayStart {
            recordQuietInterval(observation, until: latest, evidence: .inputEstimate)
            return
        }
        let roundAndSchedule = restLogOwner(at: earliest)
        if let (round, _) = roundAndSchedule, pendingBreakScheduleID != nil,
           !isDeferringBreak, !isStartingBreakEarly, earliest > round.dueAt {
            if returnAfterDue == nil, observation.quietSince <= round.dueAt {
                returnAfterDue = (round.id, observation, earliest, latest)
            }
            return
        }
        if let (round, schedule) = roundAndSchedule, pendingBreakScheduleID != nil,
           !isDeferringBreak, !isStartingBreakEarly, earliest >= round.workStartedAt,
           preferences.idleDetectionEnabled, canSettle(round, schedule: schedule, at: earliest),
           eligibleQuietTime(since: observation.quietSince, until: earliest, round: round, schedule: schedule)
             >= max(round.target, Self.minimumIdleCredit) {
            proposeIdleReturn(round, schedule: schedule, observation: observation, at: latest)
        } else {
            recordQuietInterval(observation, until: latest, evidence: .inputEstimate)
        }
    }

    private func acceptRestReturn(earliest: Date, latest: Date, resumeWork: Bool = true) -> Bool {
        guard let wait = waitingForRestReturn, earliest >= wait.completedAt else { return false }
        closePendingRestInterval(confirmedAt: latest)
        waitingForRestReturn = nil
        if resumeWork {
            beginRestObservation(at: max(latest, restObservation?.quietSince ?? latest))
            if !isPaused, let schedule = activeSchedules.first(where: { $0.id == wait.scheduleID }),
               schedule.isEnabled, isWithinWorkWindow(schedule, at: latest) {
                flexibleWorkStarted = usesFlexibleWork
            }
            scheduleAfterRestReturn(at: latest)
        }
        onEnforcementStateChanged?()
        return true
    }

    private func proposeIdleReturn(_ round: ScheduledRestRound, schedule: Schedule, observation: RestObservation, at date: Date) {
        idleReturnProposal = ConfirmedRestReturn(round: round, schedule: schedule, observation: observation,
                                               at: date, completedAt: date)
        guard roundInteraction?.roundID != round.id else { return }
        idleReturnTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            self?.settleProposedIdleReturn(roundID: round.id)
        }
    }

    private func confirmedLateReturnForSuspension(at now: Date) -> ConfirmedRestReturn? {
        guard let delayed = returnAfterDue, delayed.at <= now, let round = ordinaryRound, delayed.roundID == round.id,
              let schedule = activeSchedules.first(where: { $0.id == round.scheduleID }) else { return nil }
        let credit = scheduledIdleCredit(for: round, schedule: schedule, at: round.dueAt,
                                         quietSince: delayed.observation.quietSince, firstInput: delayed.earliest)
        guard credit.seconds >= max(round.target, Self.minimumIdleCredit) else { return nil }
        rolloverIfNeeded(now: now)
        guard canSettle(round, schedule: schedule, at: credit.at) else { return nil }
        return ConfirmedRestReturn(round: round, schedule: schedule, observation: delayed.observation,
                                   at: delayed.at, completedAt: credit.at)
    }

    private func settleProposedIdleReturn(roundID: UUID) {
        guard let proposal = idleReturnProposal, proposal.round.id == roundID,
              roundInteraction?.roundID != roundID, pendingBreakTarget == roundID else { return }
        clearIdleReturnProposal()
        settleIdleRound(proposal.round, schedule: proposal.schedule, at: proposal.completedAt, returnAt: proposal.at,
                        observation: proposal.observation)
    }

    private func clearIdleReturnProposal() {
        idleReturnTask?.cancel()
        idleReturnTask = nil
        idleReturnProposal = nil
    }

    private func finishIdleReturnWithoutCredit() {
        guard let proposal = idleReturnProposal else { return }
        clearIdleReturnProposal()
        recordQuietInterval(proposal.observation, until: proposal.at, evidence: .inputEstimate, owner: proposal.round)
    }

    private func restLogOwner(at date: Date) -> (ScheduledRestRound, Schedule)? {
        guard !isSuspended, !isPaused, pomodoro == nil, let round = ordinaryRound,
              pendingBreakScheduleID == round.scheduleID || postponedSchedule?.schedule.id == round.scheduleID,
              date >= round.workStartedAt,
              let schedule = activeSchedules.first(where: { $0.id == round.scheduleID && $0.isEnabled }),
              isWithinWorkWindow(schedule, at: date) else { return nil }
        return (round, schedule)
    }

    private func recordQuietInterval(_ observation: RestObservation, until end: Date,
                                     evidence: RestInterval.Evidence, outcome: RestInterval.Outcome? = nil,
                                     owner: ScheduledRestRound? = nil) {
        emitQuietInterval(observation, until: end, evidence: evidence, outcome: outcome,
                          owner: owner ?? restLogOwner(at: end)?.0)
    }

    private func emitQuietInterval(_ observation: RestObservation, until end: Date,
                                   evidence: RestInterval.Evidence, outcome: RestInterval.Outcome?,
                                   owner: ScheduledRestRound?) {
        guard end.timeIntervalSince(observation.quietSince) >= (owner?.target ?? Self.unownedRestThreshold) else { return }
        onRestInterval?(RestInterval(id: observation.id, scheduleID: owner?.scheduleID,
            start: observation.quietSince, end: end, startEvidence: .inputEstimate,
            endEvidence: evidence, outcome: outcome))
    }

    private func recordExplicitRestInput(at date: Date, outcome: RestInterval.Outcome? = nil) {
        let delayed = returnAfterDue.flatMap { $0.roundID == ordinaryRound?.id ? $0 : nil }
        let observation = idleReturnProposal?.observation ?? delayed?.observation ?? restObservation
        let confirmedAt = idleReturnProposal?.at ?? delayed?.at
        let pressedAt = roundInteraction.flatMap { $0.roundID == ordinaryRound?.id ? $0.pressedAt : nil } ?? date
        clearIdleReturnProposal()
        returnAfterDue = nil
        if let observation {
            let end = min(confirmedAt ?? date, pressedAt, date)
            let owner = restLogOwner(at: end)?.0
            let candidateAt = observation.candidate.flatMap { $0.at < end ? $0.at : nil }
            if confirmedAt == nil, end.timeIntervalSince(observation.quietSince) >= (owner?.target ?? Self.unownedRestThreshold),
               candidateAt != nil || (inputMonitoringAvailable && onRestInputBoundary != nil) {
                deferExplicitRestLog(DeferredExplicitRestLog(observation: observation, owner: owner,
                    cutoff: end, outcome: outcome, candidateAt: candidateAt))
            } else {
                emitQuietInterval(observation, until: end, evidence: .explicitAction, outcome: outcome, owner: owner)
            }
        }
        presence.record(.present(at: date, evidence: .explicitAction))
        beginRestObservation(at: max(date, restObservation?.quietSince ?? date))
    }

    private func deferExplicitRestLog(_ log: DeferredExplicitRestLog) {
        resolveDeferredExplicitRestLog(through: log.cutoff)
        deferredExplicitRestLog = log
        // A skip owns its round immediately. History still needs the verdict on any earlier input.
        explicitRestLogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(RestInputMonitor.maximumVerdictDelay))
            guard let self, !Task.isCancelled else { return }
            self.onRestInputBoundary?()
            guard !Task.isCancelled else { return }
            self.resolveDeferredExplicitRestLog()
        }
    }

    private func observeDeferredExplicitRestLog(_ event: RestInputEvent) {
        guard let log = deferredExplicitRestLog else { return }
        switch event {
        case .candidate(let at, _):
            guard at >= log.observation.quietSince, at < log.cutoff,
                  log.candidateAt.map({ at < $0 }) ?? true else { return }
            deferredExplicitRestLog?.candidateAt = at
        case .returned(let at):
            finishExplicitRestLogOnReturn(earliest: at, latest: at, log: log)
        case .estimatedReturn(let earliest, let latest):
            finishExplicitRestLogOnReturn(earliest: earliest, latest: latest, log: log)
        case .rejected(let at):
            guard log.candidateAt == at else { return }
            // The same input batch can deliver another candidate before the press.
            deferredExplicitRestLog?.candidateAt = nil
        case .available, .unavailable:
            break
        }
    }

    private func finishExplicitRestLogOnReturn(earliest: Date, latest: Date, log: DeferredExplicitRestLog) {
        guard earliest >= log.observation.quietSince, earliest < log.cutoff, earliest <= latest,
              log.candidateAt.map({ earliest <= $0 }) ?? true,
              log.interruptedAt.map({ latest <= $0 }) ?? true else { return }
        finishDeferredExplicitRestLog(at: min(latest, log.cutoff), evidence: .inputEstimate)
    }

    private func resolveDeferredExplicitRestLog(through date: Date? = nil) {
        guard let log = deferredExplicitRestLog else { return }
        let observedThrough = min(date ?? log.cutoff, log.interruptedAt ?? log.cutoff)
        let end = min(log.cutoff, observedThrough, log.candidateAt ?? log.cutoff)
        finishDeferredExplicitRestLog(at: end, evidence: end == log.cutoff ? .explicitAction : .interruption)
    }

    private func finishDeferredExplicitRestLog(at end: Date, evidence: RestInterval.Evidence) {
        guard let log = deferredExplicitRestLog else { return }
        deferredExplicitRestLog = nil
        explicitRestLogTask?.cancel()
        explicitRestLogTask = nil
        emitQuietInterval(log.observation, until: end, evidence: evidence, outcome: log.outcome, owner: log.owner)
    }

    private func canSettle(_ round: ScheduledRestRound, schedule: Schedule, at date: Date) -> Bool {
        guard schedule.isEnabled, isWithinWorkWindow(schedule, at: date) else { return false }
        if Calendar.current.isDate(date, inSameDayAs: statistics.date) { return !isCapReached(schedule) }
        if let prior = priorDayRound, prior.id == round.id, Calendar.current.isDate(date, inSameDayAs: prior.day) {
            return prior.capAvailable
        }
        return !isCapReached(schedule)
    }

    private func eligibleQuietTime(since start: Date, until end: Date,
                                   round: ScheduledRestRound, schedule: Schedule) -> TimeInterval {
        guard isWithinWorkWindow(schedule, at: end) else { return 0 }
        let windowStart = windowStart(for: schedule, at: end) ?? round.workStartedAt
        return max(0, end.timeIntervalSince(max(start, round.workStartedAt, windowStart)))
    }

    private func windowStart(for schedule: Schedule, at date: Date) -> Date? {
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        return schedule.windows.compactMap { window -> Date? in
            guard window.contains(hour: hour, minute: minute) else { return nil }
            let startsPreviousDay = hour * 60 + minute < window.startHour * 60 + window.startMinute
            let day = startsPreviousDay ? calendar.date(byAdding: .day, value: -1, to: date) ?? date : date
            return calendar.date(bySettingHour: window.startHour, minute: window.startMinute, second: 0, of: day)
        }.min()
    }

    private func settleIdleRound(_ round: ScheduledRestRound, schedule: Schedule, at date: Date, returnAt: Date?,
                                 observation: RestObservation?) {
        breakTimer?.cancel()
        breakTimer = nil
        clearPendingBreak()
        if date > statistics.date { rolloverIfNeeded(now: date) }
        let event = BreakEvent(scheduledAt: date, duration: round.target, level: schedule.disciplineLevel,
                               scheduleId: schedule.id)
        recordScheduleCompletion(schedule)
        let isCurrentDay = Calendar.current.isDate(date, inSameDayAs: statistics.date)
        if isCurrentDay {
            advanceScheduledBreak(for: schedule)
            countCompletedBreak(now: date)
        } else {
            onPriorDayCompletion?(round.id, date)
        }
        eventContinuation.yield(.breakCompleted(event))
        let interval = observation.map {
            RestInterval(id: $0.id, scheduleID: schedule.id, start: $0.quietSince, end: returnAt ?? date,
                         startEvidence: .inputEstimate, endEvidence: returnAt == nil ? .unknown : .inputEstimate,
                         outcome: .completed, knownThrough: returnAt == nil ? date : nil)
        }
        if let returnAt {
            if let interval { onRestInterval?(interval) }
            if !isSuspended {
                flexibleWorkStarted = usesFlexibleWork
                scheduleAfterRestReturn(at: returnAt)
            }
            onEnforcementStateChanged?()
        } else {
            beginWaitingForRestReturn(round, completedAt: date, pendingInterval: interval)
            refreshWorkHistory(at: date)
        }
    }

    private func scheduleAfterRestReturn(at date: Date) {
        scheduleNextBreak(now: max(statistics.date, date), searchFrom: date, keepMinimumLead: false)
    }

    @discardableResult
    private func finishRestPresentation(at end: Date, evidence: RestInterval.Evidence, outcome: RestInterval.Outcome?,
                                        keepForTail: Bool = false) -> RestInterval? {
        if evidence == .explicitAction { presence.record(.present(at: end, evidence: .explicitAction)) }
        guard let presentation = restPresentation else { return nil }
        restPresentation = nil
        if evidence == .explicitAction || outcome == .completed {
            beginRestObservation(at: end)
        }
        guard end >= presentation.shownAt else { return nil }
        let hasRest = outcome == .completed || end.timeIntervalSince(presentation.shownAt) >= Self.briefFullscreen
            || end.timeIntervalSince(presentation.start) >= (ordinaryRound?.target ?? Self.unownedRestThreshold)
        let interval = presentation.interval(endingAt: end, evidence: evidence, outcome: outcome,
                                             isReminderOnly: !hasRest)
        if !keepForTail { onRestInterval?(interval) }
        return interval
    }

    private func beginWaitingForRestReturn(_ round: ScheduledRestRound, completedAt: Date, pendingInterval: RestInterval?) {
        let tailDeadline = pendingInterval?.observedUntil?.addingTimeInterval(Self.fullscreenTail)
        waitingForRestReturn = RestReturnWait(roundID: round.id, scheduleID: round.scheduleID,
                                              completedAt: completedAt, pendingInterval: pendingInterval,
                                              tailDeadline: tailDeadline)
        restTailTimer?.cancel()
        if let tailDeadline {
            restTailTimer = Task {
                let delay = tailDeadline.timeIntervalSinceNow
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard !Task.isCancelled else { return }
                await waitForRestInput(at: tailDeadline)
                guard !Task.isCancelled else { return }
                closePendingRestInterval()
            }
        }
        ordinaryRound = nil
        eventContinuation.yield(.scheduleIdle)
        onEnforcementStateChanged?()
    }

    private func closePendingRestInterval(confirmedAt: Date? = nil) {
        guard let wait = waitingForRestReturn, let interval = wait.pendingInterval else { return }
        waitingForRestReturn?.pendingInterval = nil
        restTailTimer?.cancel()
        restTailTimer = nil
        let confirmedEnd = confirmedAt.flatMap { at in
            at >= interval.end && (wait.tailDeadline.map { at <= $0 } ?? true) ? at : nil
        }
        let legacyIdleCutoff = interval.observedFrom == nil && interval.endEvidence == .unknown
            ? wait.completedAt : nil
        let result = RestInterval(id: interval.id, scheduleID: interval.scheduleID, start: interval.start,
                                  end: confirmedEnd ?? interval.end, startEvidence: interval.startEvidence,
                                  endEvidence: confirmedEnd == nil ? interval.endEvidence : .inputEstimate,
                                  observedFrom: interval.observedFrom, observedUntil: interval.observedUntil,
                                  outcome: interval.outcome,
                                  knownThrough: confirmedEnd == nil ? interval.knownThrough ?? legacyIdleCutoff : nil)
        if result.start < result.end { onRestInterval?(result) }
        onEnforcementStateChanged?()
    }
}

extension BreakCoordinator {
    private var workSchedules: [Schedule] {
        activeSchedules.filter { $0.isEnabled && !isCapReached($0) }
    }

    private var workCoverage: OrdinaryWorkTimeline.Coverage {
        guard pomodoro == nil, currentBreak == nil, postponedSchedule == nil, !isSuspended,
              !isPaused, !isDeferringBreak, breakTimer != nil, pendingBreakDate != nil else {
            return .inactive
        }
        let schedules = workSchedules
        guard !schedules.isEmpty else { return .inactive }
        return usesFlexibleWork ? .flexible : .fixed(schedules, Calendar.current)
    }

    public func refreshWorkHistory(at now: Date = Date()) {
        beginContinuousWorkEpisodeIfNeeded(at: now)
        guard onWorkInterval != nil else { return }
        let intervals = workTimeline.observe(at: now, coverage: workCoverage)
        publishWorkIntervals(intervals)
        let nextObservation = workTimeline.nextObservationAt
        guard workObservation?.date != nextObservation else { return }
        workObservation?.task.cancel()
        workObservation = nextObservation.map { next in
            let delay = max(0, next.timeIntervalSince(now))
            let task = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.workObservation = nil
                self.refreshWorkHistory()
            }
            return (next, task)
        }
    }

    /// Ends capture before quitting while the original reminder state is still available.
    public func finishStatisticsCapture(at now: Date = Date()) {
        workObservation?.task.cancel()
        workObservation = nil
        let intervals = workTimeline.observe(at: now, coverage: .inactive)
        publishWorkIntervals(intervals)
        finishInputCoverage(at: now)
    }

    private func publishWorkIntervals(_ intervals: [WorkInterval]) {
        guard let onWorkInterval else { return }
        for interval in intervals {
            let gapCheckpoint = inputGap.flatMap { gap in
                interval.knownThrough > gap.start
                    ? InputObservationGap(id: gap.id, start: gap.start, end: nil, knownThrough: interval.knownThrough)
                    : nil
            }
            onWorkInterval(interval, gapCheckpoint)
        }
    }

    public func statisticsHistory(_ history: BreakHistory, at now: Date) -> BreakHistory {
        var projection = history
        for interval in workTimeline.projecting(at: now) {
            projection.recordWorkInterval(interval)
        }
        if let inputGap, inputGap.start < now {
            projection.recordInputObservationGap(InputObservationGap(id: inputGap.id, start: inputGap.start, end: now))
        }
        return projection
    }

    private func beginInputCoverage(at date: Date) {
        guard !isSuspended, pomodoro == nil else { return }
        inputCoverageBeganAt = date
        if restObserverConfigured, !inputMonitoringAvailable { beginInputGap(at: date) }
    }

    private func finishInputCoverage(at date: Date) {
        inputCoverageBeganAt = nil
        finishInputGap(at: date)
    }

    private func beginInputGap(at date: Date) {
        guard inputGap == nil else { return }
        let gap = InputObservationGap(start: date, end: nil)
        inputGap = gap
        onInputObservationGap?(gap)
    }

    private func finishInputGap(at date: Date) {
        guard let inputGap else { return }
        self.inputGap = nil
        onInputObservationGap?(InputObservationGap(id: inputGap.id, start: inputGap.start, end: max(inputGap.start, date)))
    }
}
