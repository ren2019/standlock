import SwiftUI
import Combine
import Coordination
import StandLockCore
import Scheduling
import Detection

@MainActor
private final class OnboardingWindowCloseDelegate: NSObject, NSWindowDelegate {
    private let onClose: () -> Void

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated {
            onClose()
        }
        return false
    }
}

@MainActor
final class AppCoordinator: ObservableObject {
    @Published var nextBreakTime: Date?
    @Published private(set) var breakScheduledAt: Date?
    @Published var isBreakActive: Bool = false
    @Published var currentBreakRemaining: TimeInterval = 0
    @Published var currentLevel: DisciplineLevel = .gentle
    @Published var todayStats: BreakStatistics = BreakStatistics()
    @Published var deferralReason: DeferralReason?
    @Published private(set) var pausePresentation: PausePresentation?
    @Published private(set) var canStartBreakNow = false
    @Published private(set) var pendingBreakTarget: UUID?
    @Published private(set) var isWaitingForWork = false

    var isPaused: Bool { pausePresentation?.isPaused == true }
    var pausedUntil: Date? { pausePresentation?.resumeAt }
    var pauseMenuBarDisplay: PausePresentation.MenuBarDisplay? {
        pausePresentation?.menuBarDisplay(
            at: Date(), reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }
    @Published var schedules: [Schedule] = []
    @Published var preferences: AppPreferences = AppPreferences()
    @Published var sharesLocalStatus = UserDefaults.standard.bool(forKey: AppCoordinator.localStatusSharingKey) {
        didSet {
            guard oldValue != sharesLocalStatus else { return }
            UserDefaults.standard.set(sharesLocalStatus, forKey: Self.localStatusSharingKey)
            updateLocalStatusPublisher()
        }
    }
    @Published var hasCompletedOnboarding: Bool = false
    @Published private(set) var breakProgress: Double = 0
    @Published private(set) var menuBarTimerText: String?
    @Published var breakHistory: BreakHistory = BreakHistory()
    /// The running Pomodoro session, nil when none runs.
    @Published private(set) var pomodoroStatus: PomodoroStatus?

    let languageStore = LanguageStore()
    let themeStore = ThemeStore()
    let settingsNavigation = SettingsNavigation()
    let permissionChecker: PermissionChecker
    private let breakSoundPlayer = BreakSoundPlayer()
    private static let localStatusSharingKey = "sharesLocalStatus"
    private lazy var localStatusPublisher: LocalStatusPublisher = {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.yagizdokumaci.standlock.debug"
        let directory = URL.applicationSupportDirectory
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("LocalStatus", isDirectory: true)
        return LocalStatusPublisher(directory: directory, notificationName: .init(bundleID + ".localStatusDidChange")) {
            [weak self] in
            let now = Date()
            let plan = self?.coordinator?.localStatus(now: now) ?? (.inactive, nil, 0, nil)
            return LocalStatusSnapshot(
                updatedAt: now, planState: plan.planState, nextBreakAt: plan.nextBreakAt,
                postponeCount: plan.postponeCount,
                inputIdleSeconds: IdleDetector().idleDuration(),
                continuousWorkStartedAt: plan.continuousWorkStartedAt
            )
        }
    }()

    private var coordinator: BreakCoordinator?
    private let restInputMonitor = RestInputMonitor()
    private var screenLockObserver: ScreenLockObserver?
    private var carriedEnforcement = (state: EnforcementState(), day: Date())
    /// One store shared by the Settings list and the coordinator, so it survives the coordinator
    /// rebuilds that follow a schedule edit.
    private let calendarDetector = CalendarDetector()
    @Published private(set) var availableCalendars: [CalendarInfo] = []
    private let overlayController: OverlayWindowController
    private var eventListenerTask: Task<Void, Never>?
    private var breakTrackingSave: Task<Void, Never>?
    private var progressTimer: Task<Void, Never>?
    private var loadedExercises: [Exercise] = []
    private var onboardingWindow: NSWindow?
    private var onboardingWindowDelegate: OnboardingWindowCloseDelegate?
    /// Restored when onboarding ends. Not found by scanning `NSApp.windows`: the status bar
    /// window is always there and visible, so a scan never let the Dock icon go.
    private var policyBeforeOnboarding: NSApplication.ActivationPolicy = .accessory
    private var permissionSyncCancellable: AnyCancellable?
    private var calendarStatusCancellable: AnyCancellable?
    /// Tracks the calendar grant so the store is reset exactly on the false -> true transition.
    private var lastCalendarAuthorized = false
    /// Set when the last run died with a break on screen; handed to every coordinator build
    /// until the first break opens.
    private var launchGuard: LaunchGuard?
    /// When the break now on screen came up. Written synchronously by UserDefaults, so it
    /// survives a crash or `kill -9`; a forced power-off seconds after the write may lose it.
    private static let breakOnScreenKey = "breakOnScreenSince"
    private static let breakTrackingKey = "breakTrackingSnapshot"
    private static let pauseDeadlineKey = "pauseResumeAt"
    /// When the last launch that found that marker happened. Read by the Troubleshooting page,
    /// which outlives the one alert shown at that launch.
    static let lastUncleanExitKey = "lastUncleanExitAt"

    init() {
        permissionChecker = PermissionChecker(languageStore: languageStore)
        overlayController = OverlayWindowController(languageStore: languageStore, themeStore: themeStore)
        // Before the first window appears, so a stored Light or Dark choice is already
        // in force rather than repainting a frame after launch.
        themeStore.applyAppearance()
        loadExercises()
        loadData()
        applyCalendarPreferences()
        refreshAvailableCalendars()
        syncPreferencesWithPermissions()
        startProgressTimer()
        // Quitting must not hand back a fresh interval, cap and tier on relaunch.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.coordinator?.finishStatisticsCapture()
                self?.restInputMonitor.stop()
                self?.saveBreakTracking()
                self?.savePomodoroSession()
                self?.localStatusPublisher.stop()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .standLockReopen, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.bringOnboardingForward() else { return }
                self.settingsNavigation.open(nil)
            }
        }
        permissionSyncCancellable = permissionChecker.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncPreferencesWithPermissions()
            }
        lastCalendarAuthorized = permissionChecker.calendarIntegrationAvailable
        calendarStatusCancellable = permissionChecker.$calendarStatus
            .receive(on: RunLoop.main)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.handleCalendarAuthorizationChange()
            }
        Task { await permissionChecker.pollContinuously() }
        // Read and removed here: the guard lives in memory from now on, and the next break
        // writes a fresh marker of its own.
        launchGuard = UncleanExit.launchGuard(
            breakOnScreenSince: UserDefaults.standard.object(forKey: Self.breakOnScreenKey) as? Date, now: Date()
        )
        UserDefaults.standard.removeObject(forKey: Self.breakOnScreenKey)
        // Always built: a Pomodoro session runs with no schedule enabled.
        let startedAt = Date()
        startCoordinator(restoring: carriedStateForToday(at: startedAt), now: startedAt)
        restoreSavedPomodoroSession()
        restoreSavedPause()
        connectWorkHistory(at: startedAt)
        restInputMonitor.start { [weak self] event in self?.coordinator?.observeRestInput(event) }
        observeSystemInterruptions()
        updateLocalStatusPublisher()
        if launchGuard != nil {
            UserDefaults.standard.set(Date(), forKey: Self.lastUncleanExitKey)
            // A run loop block, not a Task: `runModal` inside a main-actor job holds the main
            // queue, so the grace would stop while the alert is up and the break open on OK.
            RunLoop.main.perform { [languageStore] in
                MainActor.assumeIsolated { UncleanExitNotice.show(languageStore: languageStore) }
            }
        }
        if !hasCompletedOnboarding {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(0.5))
                self.showOnboardingIfNeeded()
            }
        }
    }

    private func loadExercises() {
        guard let url = Bundle.main.url(forResource: "Exercises", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([Exercise].self, from: data) else { return }
        loadedExercises = decoded
    }

    private func updateLocalStatusPublisher() {
        if sharesLocalStatus {
            localStatusPublisher.start()
        } else {
            localStatusPublisher.stop()
        }
    }

    // MARK: - Persistence

    private func loadData() {
        hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")

        if let data = UserDefaults.standard.data(forKey: "schedules"),
           let decoded = try? JSONDecoder().decode([Schedule].self, from: data) {
            // An older build let two schedules run together; the one stored first stays on.
            schedules = decoded.turningOffOverlaps()
            if schedules != decoded { saveSchedules() }
        }

        if let data = UserDefaults.standard.data(forKey: "preferences"),
           let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data) {
            preferences = decoded
        }

        if let prefData = UserDefaults.standard.data(forKey: "preferences"),
           let json = try? JSONSerialization.jsonObject(with: prefData) as? [String: Any],
           let raw = json["escalationLevel"] as? Int, raw > 0 {
            for i in schedules.indices { schedules[i].progressiveEnforcement = true }
            saveSchedules()
            savePreferences()
        }

        loadBreakTracking()
    }

    private func loadBreakTracking() {
        let defaults = UserDefaults.standard
        let decoder = JSONDecoder()
        func load<Value: Decodable>(_ key: String, as type: Value.Type) -> Value? {
            defaults.data(forKey: key).flatMap { try? decoder.decode(type, from: $0) }
        }

        let snapshot = load(Self.breakTrackingKey, as: BreakTrackingSnapshot.self)
        let now = Date()
        let state = snapshot?.enforcement ?? load("enforcementState", as: EnforcementState.self) ?? EnforcementState()
        let day = snapshot?.enforcementDay ?? (defaults.object(forKey: "enforcementStateDay") as? Date) ?? now
        carriedEnforcement = (state, day)
        breakHistory = snapshot?.history ?? load("breakHistory", as: BreakHistory.self) ?? BreakHistory()
        let rawStatistics = snapshot?.statistics ?? load("statistics", as: BreakStatistics.self)
        syncScheduledWeekdays()

        let durations = historySchedules.map(\.breakDuration)
        let average = durations.isEmpty ? 300 : durations.reduce(0, +) / Double(durations.count)
        todayStats = breakHistory.restoreAtLaunch(at: now, savedStatistics: rawStatistics,
                                                  hasActiveSchedule: !durations.isEmpty, averageBreakDuration: average)
        saveBreakTracking()
    }

    private func restoreSavedPause() {
        guard let deadline = UserDefaults.standard.object(forKey: Self.pauseDeadlineKey) as? Date else { return }
        guard coordinator?.pomodoroSession == nil else {
            clearPausePresentation()
            return
        }
        coordinator?.restorePause(until: deadline)
    }

    private func clearPausePresentation() {
        pausePresentation = nil
        UserDefaults.standard.removeObject(forKey: Self.pauseDeadlineKey)
    }

    func saveSchedules() {
        guard let data = try? JSONEncoder().encode(schedules) else { return }
        UserDefaults.standard.set(data, forKey: "schedules")
        syncScheduledWeekdays()
    }

    /// The streak reads this to tell a missed day from one no schedule runs on.
    private func syncScheduledWeekdays() {
        if preferences.workScheduleMode == .flexible {
            breakHistory.scheduledWeekdays = DaySelection.everyDay.activeDays
            return
        }
        breakHistory.scheduledWeekdays = schedules.filter(\.isEnabled)
            .reduce(into: Set<Weekday>()) { $0.formUnion($1.days.activeDays) }
    }

    func savePreferences(at now: Date = Date()) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        UserDefaults.standard.set(data, forKey: "preferences")
        coordinator?.updatePreferences(enforceablePreferences, now: now)
        syncScheduledWeekdays()
        // The look-ahead window and the calendar selection live in the detector, not in the
        // preferences the coordinator holds, so they have to be pushed separately or they only
        // land on the next coordinator rebuild.
        applyCalendarPreferences()
        updateMenuBarTimer()
        localStatusPublisher.refreshForPlanChange()
    }

    /// The Settings list reads this; refreshed on launch and whenever permissions change.
    func refreshAvailableCalendars() {
        availableCalendars = calendarDetector.availableCalendars()
    }

    /// The detector owns the look-ahead and the calendar selection, so both have to be pushed
    /// into it whenever the preferences change or a coordinator is built.
    private func applyCalendarPreferences() {
        calendarDetector.lookAheadMinutes = preferences.calendarLookAheadMinutes
        calendarDetector.calendarSelectionMode = preferences.calendarSelectionMode
        calendarDetector.selectedCalendarIdentifiers = Set(preferences.selectedCalendarIdentifiers)
    }

    private func handleCalendarAuthorizationChange() {
        let authorized = permissionChecker.calendarIntegrationAvailable
        if authorized && !lastCalendarAuthorized {
            calendarDetector.resetStore()
        }
        lastCalendarAuthorized = authorized
        refreshAvailableCalendars()
    }

    private func syncPreferencesWithPermissions() {
        var prefsChanged = false
        if preferences.calendarDetectionEnabled && !permissionChecker.calendarIntegrationAvailable {
            preferences.calendarDetectionEnabled = false
            prefsChanged = true
        }
        if prefsChanged {
            savePreferences()
        }

        // Strict is gated at the point the schedules reach the coordinator, never written back
        // to the stored ones. A permission read is instantaneous and can be briefly false --
        // a login-item cold start before TCC is warm, an event tap that fails for reasons other
        // than permission, a checkbox toggled off and back on. Persisting the downgrade turned
        // any of those into silent, unrecoverable config loss.
        let strictAvailable = permissionChecker.strictModeAvailable
        guard lastStrictModeAvailable != strictAvailable else { return }
        lastStrictModeAvailable = strictAvailable
        if preferences.workScheduleMode == .flexible {
            coordinator?.updatePreferences(enforceablePreferences)
            coordinator?.replaceFixedSchedules(enforceableSchedules())
        }
        // A Strict session is gated too, even after its Strict schedule was switched off.
        if coordinator != nil,
           (preferences.workScheduleMode == .fixed && schedules.contains(where: scheduleUsesStrict))
            || (coordinator?.pomodoroSession != nil && pomodoroRequestedLevel == .strict) {
            restartCoordinator()
        }
    }

    private var lastStrictModeAvailable: Bool?

    /// Enabled schedules with Strict reduced to Firm while the permissions it needs are missing.
    /// Firm, not Gentle: Strict is chosen for maximum friction, and Gentle's first tier is a
    /// plain skip button, so a permission blip would hand the user a break they can dismiss
    /// instantly. Firm keeps real friction (delay plus phrase) and needs no permission at all --
    /// only Strict installs the event tap, in `OverlayWindowController.showOverlay`.
    private func enforceableSchedules() -> [Schedule] {
        schedules.filter(\.isEnabled).map { schedule in
            var gated = schedule
            gated.disciplineLevel = enforceable(schedule.disciplineLevel)
            return gated
        }
    }

    private var enforceablePreferences: AppPreferences {
        var values = preferences
        values.flexibleWork.disciplineLevel = enforceable(values.flexibleWork.disciplineLevel)
        return values
    }

    var configuredScheduleSettings: [Schedule] {
        schedules + [preferences.flexibleWork.schedule]
    }

    var currentScheduleSettings: Schedule? {
        preferences.workScheduleMode == .flexible
            ? preferences.flexibleWork.schedule : schedules.first(where: \.isEnabled)
    }

    /// Strict needs its permissions now; without them it runs as Firm.
    private func enforceable(_ level: DisciplineLevel) -> DisciplineLevel {
        level == .strict && !permissionChecker.strictModeAvailable ? .firm : level
    }

    private var historySchedules: [Schedule] {
        preferences.workScheduleMode == .flexible
            ? [preferences.flexibleWork.schedule] : schedules.filter(\.isEnabled)
    }

    private func recordStatistics(_ stats: BreakStatistics) {
        breakHistory.recordDay(stats, hasActiveSchedule: !historySchedules.isEmpty)
        todayStats = stats
        queueBreakTrackingSave()
    }

    private func recordRestInterval(_ interval: RestInterval) {
        guard breakHistory.recordInterval(interval) else { return }
        queueBreakTrackingSave()
    }

    private func recordPriorDayCompletion(roundID: UUID, on date: Date) {
        guard breakHistory.recordPriorDayCompletion(roundID: roundID, on: date) else { return }
        queueBreakTrackingSave()
    }

    private func recordPriorDaySkip(roundID: UUID, on date: Date) {
        guard breakHistory.recordPriorDaySkip(roundID: roundID, on: date) else { return }
        queueBreakTrackingSave()
    }

    func correctRestInterval(id: UUID, with correction: RestInterval.Correction?) {
        guard breakHistory.correctInterval(id: id, with: correction) else { return }
        saveBreakTracking()
    }

    func statisticsHistory(at now: Date) -> BreakHistory {
        coordinator?.statisticsHistory(breakHistory, at: now) ?? breakHistory
    }

    // MARK: - Coordinator Lifecycle

    private func startCoordinator(restoring state: EnforcementState,
                                  pomodoro: (session: PomodoroSession, level: DisciplineLevel)? = nil,
                                  now: Date) {
        let scheduler = ScheduleEvaluator()
        applyCalendarPreferences()
        let detector = CompositeDetector(calendar: calendarDetector)
        let breakCoordinator = BreakCoordinator(
            scheduler: scheduler, detector: detector, locker: overlayController
        )
        self.coordinator = breakCoordinator
        breakCoordinator.exercises = loadedExercises

        overlayController.onSkip = { [weak breakCoordinator] at in
            breakCoordinator?.skipActiveBreak(now: at)
        }
        overlayController.onComplete = { [weak breakCoordinator] at, automatically in
            breakCoordinator?.completeActiveBreak(now: at, automatically: automatically)
        }
        overlayController.onEscape = { [weak breakCoordinator] at in
            breakCoordinator?.escapeActiveBreak(now: at)
        }
        overlayController.onPostpone = { [weak breakCoordinator] at in
            breakCoordinator?.postponeActiveBreak(now: at)
        }
        breakCoordinator.onStatisticsUpdated = { [weak self] in self?.recordStatistics($0) }
        breakCoordinator.onRestInputBoundary = { [weak self] in self?.restInputMonitor.flushBoundary() }
        breakCoordinator.onRestInterval = { [weak self] in self?.recordRestInterval($0) }
        breakCoordinator.onInputObservationGap = { [weak self] gap in
            guard let self, self.breakHistory.recordInputObservationGap(gap) else { return }
            self.saveBreakTracking()
        }
        breakCoordinator.onPriorDayCompletion = { [weak self] id, date in
            self?.recordPriorDayCompletion(roundID: id, on: date)
        }
        breakCoordinator.onPriorDaySkip = { [weak self] id, date in
            self?.recordPriorDaySkip(roundID: id, on: date)
        }
        breakCoordinator.onEnforcementStateChanged = { [weak self] in self?.queueBreakTrackingSave() }

        breakCoordinator.onBreakOnScreenChanged = { since in
            if let since {
                UserDefaults.standard.set(since, forKey: Self.breakOnScreenKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.breakOnScreenKey)
            }
        }
        breakCoordinator.start(with: enforceableSchedules(),
                               preferences: enforceablePreferences,
                               statistics: todayStats,
                               restoring: state,
                               pomodoro: pomodoro,
                               launchGuard: launchGuard, now: now)
        if let availability = restInputMonitor.availability(at: now) {
            breakCoordinator.observeRestInput(availability)
        }

        eventListenerTask = Task {
            for await event in breakCoordinator.events {
                handleEvent(event)
            }
        }
    }

    private func connectWorkHistory(at now: Date) {
        coordinator?.onWorkInterval = { [weak self] interval, gapCheckpoint in
            guard let self else { return }
            let workChanged = self.breakHistory.recordWorkInterval(interval)
            let gapChanged = gapCheckpoint.map { self.breakHistory.recordInputObservationGap($0) } ?? false
            if workChanged || gapChanged { self.saveBreakTracking() }
        }
        coordinator?.refreshWorkHistory(at: now)
    }

    private func stopCoordinator(at now: Date) {
        coordinator?.onEnforcementStateChanged = nil
        eventListenerTask?.cancel()
        eventListenerTask = nil
        coordinator?.stop(now: now)
        coordinator = nil
        overlayController.onSkip = nil
        overlayController.onComplete = nil
        overlayController.onEscape = nil
        overlayController.onPostpone = nil
        clearActiveBreakState()
        deferralReason = nil
        // The rebuilt coordinator reports a carried session again.
        pomodoroStatus = nil
    }

    /// Nobody else can clear the published break state once the coordinator is gone: `stop()`
    /// pulls the overlay down without yielding an event, and the listener that would have
    /// carried one is cancelled just above. Leaving it set made the menu bar report a break in
    /// progress with no overlay on screen -- and kept the quick actions disabled -- until the
    /// next break fired. Reachable by editing a schedule while a break is up.
    ///
    /// `nextBreakTime` and `breakScheduledAt` are deliberately left alone: `breakProgressAnchor`
    /// compares the surviving `nextBreakTime` against the re-armed slot to decide whether the
    /// interval is the same one. Clearing them here restarts the progress ring on every rebuild.
    private func clearActiveBreakState() {
        isBreakActive = false
        currentBreakRemaining = 0
        breakProgress = 0
        menuBarTimerText = nil
    }

    private func carriedStateForToday(at now: Date) -> EnforcementState {
        var state = carriedEnforcement.state
        if !Calendar.current.isDate(carriedEnforcement.day, inSameDayAs: now) {
            state.dailyBreakCounts.removeAll()
            state.escalationTiers.removeAll()
            state.cycleIndices.removeAll()
            state.pendingBreakDates.removeAll()
            if coordinator?.hasPendingSystemInterruption != true {
                state.repetitionIndices.removeAll()
                state.postponedScheduleID = nil
                state.postponedScheduleCount = 0
                state.postponedScheduleSlot = nil
            }
        }
        // The coordinator carries a disabled schedule's slot without knowing whether the
        // schedule still exists; a deleted one's slot stops here.
        let ids = Set(schedules.map(\.id))
        state.pendingBreakDates = state.pendingBreakDates.filter { ids.contains($0.key) }
        return state
    }

    private func queueBreakTrackingSave() {
        guard breakTrackingSave == nil else { return }
        breakTrackingSave = Task { [weak self] in
            guard !Task.isCancelled else { return }
            self?.saveBreakTracking()
        }
    }

    private func saveBreakTracking() {
        breakTrackingSave?.cancel()
        breakTrackingSave = nil
        if let coordinator {
            carriedEnforcement = (coordinator.captureEnforcementState(), coordinator.currentStatistics.date)
        }
        let snapshot = BreakTrackingSnapshot(history: breakHistory, statistics: todayStats,
                                             enforcement: carriedEnforcement.state,
                                             enforcementDay: carriedEnforcement.day)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: Self.breakTrackingKey)
    }

    // MARK: - Pomodoro

    private static let pomodoroSessionKey = "pomodoroSession"

    /// The level the session asked for (S87), before the Strict gate. Kept here, not read back
    /// from `pomodoroStatus`: that is filled a turn late and holds the gated level, so a permission
    /// blip would stick for the rest of the session.
    private var pomodoroRequestedLevel: DisciplineLevel?

    private var strictestEnabledLevel: DisciplineLevel {
        DisciplineLevel.strictest(of: schedules.filter(\.isEnabled).map(\.disciplineLevel))
    }

    func startPomodoro() {
        clearPausePresentation()
        let level = strictestEnabledLevel
        pomodoroRequestedLevel = level
        coordinator?.startPomodoro(preferences.pomodoro, level: enforceable(level))
    }

    func stopPomodoro() {
        coordinator?.stopPomodoro()
    }

    func skipPomodoroPhase() {
        coordinator?.skipPomodoroPhase()
    }

    private func savePomodoroSession() {
        guard let session = coordinator?.pomodoroSession,
              let data = try? JSONEncoder().encode(session)
        else {
            UserDefaults.standard.removeObject(forKey: Self.pomodoroSessionKey)
            return
        }
        UserDefaults.standard.set(data, forKey: Self.pomodoroSessionKey)
    }

    /// Same day only, as `EnforcementState`; an older session is dropped and counted as
    /// abandoned on the day it started. The level is picked again: permissions may have
    /// changed while the app was closed.
    private func restoreSavedPomodoroSession() {
        guard let data = UserDefaults.standard.data(forKey: Self.pomodoroSessionKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.pomodoroSessionKey)
        guard let session = try? JSONDecoder().decode(PomodoroSession.self, from: data) else { return }
        guard session.isRestorable(now: Date()) else {
            breakHistory = breakHistory.recordingAbandoned(session)
            saveBreakTracking()
            return
        }
        let level = strictestEnabledLevel
        pomodoroRequestedLevel = level
        coordinator?.restorePomodoro(session, level: enforceable(level))
    }

    private func restartCoordinator(at now: Date = Date()) {
        restInputMonitor.flushBoundary()
        // Captured before the teardown: every counter below lives on the coordinator instance,
        // so a rebuild would otherwise re-arm the daily cap from zero and restart the interval
        // cycle -- editing a schedule at noon quietly undid the morning's enforcement.
        saveBreakTracking()
        let state = carriedStateForToday(at: now)
        let interruptionCarriesPause = coordinator?.hasPendingSystemInterruption == true
        let pauseDeadline = coordinator?.pausedUntil
        // A session keeps its own level across a rebuild (S87 picks it at start), gated again here.
        let session = coordinator?.pomodoroSession
        // Nil once the guarded break opened; read back in the same turn, as the state above.
        launchGuard = coordinator?.launchGuard
        stopCoordinator(at: now)
        // Starting a session ended any pause, so there is none to re-apply with one.
        startCoordinator(restoring: state,
                         pomodoro: session.map { ($0, enforceable(pomodoroRequestedLevel ?? strictestEnabledLevel)) },
                         now: now)
        if session != nil {
            clearPausePresentation()
        } else if let pauseDeadline {
            if !interruptionCarriesPause { coordinator?.pause(until: pauseDeadline, now: now) }
            pausePresentation = .paused(resumeAt: pauseDeadline)
        } else if isPaused {
            clearPausePresentation()
        }
        connectWorkHistory(at: now)
        clearNextBreakIfIdle()
        localStatusPublisher.refreshForPlanChange()
    }

    /// With no enabled schedule and no session nothing is armed; the stale countdown would
    /// otherwise stay on the menu bar and keep `NextBreakState` counting down.
    private func clearNextBreakIfIdle() {
        guard pomodoroStatus == nil, coordinator?.pomodoroSession == nil,
              schedules.filter(\.isEnabled).isEmpty else { return }
        nextBreakTime = nil
        breakScheduledAt = nil
        breakProgress = 0
        updateMenuBarTimer()
    }

    // MARK: - Event Handling

    private func handleEvent(_ event: CoordinatorEvent) {
        switch event {
        case .nextBreakScheduled(let date, let deferralReason):
            self.deferralReason = deferralReason
            // Not always `Date()`: a rebuilt coordinator re-arms the slot it inherited, and
            // re-anchoring on that collapses the interval the ring measures to whatever is left
            // of it -- editing a schedule twenty seconds before a break emptied the menu bar
            // icon and refilled it over those twenty seconds.
            breakScheduledAt = breakProgressAnchor(
                existingAnchor: breakScheduledAt,
                existingNextBreak: nextBreakTime,
                newNextBreak: date
            )
            nextBreakTime = date
            recalculateProgress()
            updateMenuBarTimer()
            if menuBarTimerText != nil {
                progressTimer?.cancel()
                startProgressTimer()
            }

        case .scheduleIdle:
            nextBreakTime = nil
            breakScheduledAt = nil
            deferralReason = nil
            breakProgress = 0
            updateMenuBarTimer()

        case .breakStarted(let e):
            deferralReason = nil
            isBreakActive = true
            currentBreakRemaining = e.duration
            currentLevel = e.level
            breakProgress = 1.0

        case .breakCompleted, .breakSkipped, .breakEscaped:
            clearActiveBreakState()

        case .breakDeferred(let reason, _):
            if isBreakActive { clearActiveBreakState() }
            deferralReason = reason
            if reason == .postponed {
                nextBreakTime = nil
                breakScheduledAt = nil
                breakProgress = 0
                updateMenuBarTimer()
            }

        case .schedulePaused(let until):
            pausePresentation = .paused(resumeAt: until)
            UserDefaults.standard.set(until, forKey: Self.pauseDeadlineKey)
            menuBarTimerText = nil
            progressTimer?.cancel()
            startProgressTimer()

        case .scheduleResumed(let reason):
            switch reason {
            case .automatic, .manual:
                pausePresentation = nil
            case .expired:
                if isPaused {
                    pausePresentation = .expired(
                        cueUntil: Date().addingTimeInterval(PausePresentation.cueDuration)
                    )
                    progressTimer?.cancel()
                    startProgressTimer()
                }
            }
            UserDefaults.standard.removeObject(forKey: Self.pauseDeadlineKey)
            updateMenuBarTimer()

        case .breakCue(let cue):
            breakSoundPlayer.play(cue)

        case .pomodoroChanged(let status):
            pomodoroStatus = status
            savePomodoroSession()
            if status == nil {
                // The countdown pointed at the session; the schedules send their own next break
                // right after this, if they arm one (a reached daily cap arms none).
                nextBreakTime = nil
                breakScheduledAt = nil
                breakProgress = 0
                updateMenuBarTimer()
            }

        case .statisticsUpdated:
            break

        case .pomodoroDropped(let session):
            breakHistory = breakHistory.recordingAbandoned(session)
            saveBreakTracking()
        }
        refreshQuickActions()
        localStatusPublisher.refreshForPlanChange()
    }

    private func refreshQuickActions() {
        if pendingBreakTarget != coordinator?.pendingBreakTarget {
            pendingBreakTarget = coordinator?.pendingBreakTarget
        }
        let available = coordinator?.canStartBreakNow == true
        if canStartBreakNow != available { canStartBreakNow = available }
        let waiting = coordinator?.isWaitingForWork == true
        if isWaitingForWork != waiting { isWaitingForWork = waiting }
    }

    // MARK: - Schedule Management

    /// A schedule turned on or saved wins: the enabled ones whose hours it shares turn off,
    /// because two running together starve the longer interval (`turningOffOverlaps`).
    func addSchedule(_ schedule: Schedule) {
        let now = Date()
        schedules.append(schedule)
        schedules = schedules.turningOffOverlaps(keeping: schedule.id)
        saveSchedules()
        applyFixedScheduleChanges(at: now)
    }

    func updateSchedule(_ schedule: Schedule) {
        if let index = schedules.firstIndex(where: { $0.id == schedule.id }) {
            let now = Date()
            schedules[index] = schedule
            schedules = schedules.turningOffOverlaps(keeping: schedule.id)
            saveSchedules()
            applyFixedScheduleChanges(at: now)
        }
    }

    /// Every Strict schedule, on or off, saved as Firm. Not `changeDisciplineLevel`, which only
    /// touches the running coordinator and is lost on the next rebuild.
    func lowerStrictToFirm() {
        schedules = schedules.strictLoweredToFirm()
        preferences.flexibleWork.disciplineLevel = preferences.flexibleWork.disciplineLevel.loweredFromStrict
        savePreferences()
        // A running session keeps the level it started with across the rebuild.
        pomodoroRequestedLevel = pomodoroRequestedLevel?.loweredFromStrict
        saveSchedules()
        restartCoordinator()
    }

    func deleteSchedule(_ schedule: Schedule) {
        let now = Date()
        schedules.removeAll { $0.id == schedule.id }
        saveSchedules()
        applyFixedScheduleChanges(at: now)
    }

    private func applyFixedScheduleChanges(at now: Date) {
        if preferences.workScheduleMode == .flexible {
            coordinator?.replaceFixedSchedules(enforceableSchedules(), now: now)
        } else {
            restartCoordinator(at: now)
        }
    }

    /// Replaces both profiles without dismissing an already-started break during a mode change.
    func applyImport(preferences: AppPreferences, schedules: [Schedule]) {
        let now = Date()
        let preserveRunningPlan = self.preferences.workScheduleMode != preferences.workScheduleMode
            || preferences.workScheduleMode == .flexible
        self.schedules = schedules.turningOffOverlaps()
        if preserveRunningPlan { coordinator?.replaceFixedSchedules(enforceableSchedules(), now: now) }
        self.preferences = preferences
        saveSchedules()
        savePreferences(at: now)
        syncPreferencesWithPermissions()
        if !preserveRunningPlan { restartCoordinator(at: now) }
    }

    // MARK: - Quick Actions

    func startWork() {
        coordinator?.startWork()
        refreshQuickActions()
    }

    func beginRoundInteraction(target: UUID, at pressedAt: Date) -> (() -> Void)? {
        guard let coordinator, let id = coordinator.beginRoundInteraction(target: target, at: pressedAt) else { return nil }
        return { [weak coordinator] in coordinator?.finishRoundInteraction(id) }
    }

    func startBreakNow(target: UUID) {
        coordinator?.startBreakNow(target: target)
        refreshQuickActions()
    }

    func skipNextBreak(target: UUID) {
        coordinator?.skipNextBreak(target: target)
    }

    func pauseSchedule(for duration: TimeInterval) {
        coordinator?.pause(for: duration)
    }

    func resumeSchedule() {
        clearPausePresentation()
        breakProgress = 0
        breakScheduledAt = nil
        nextBreakTime = nil
        if let coordinator {
            coordinator.resume()
        } else if !schedules.filter(\.isEnabled).isEmpty {
            let now = Date()
            startCoordinator(restoring: carriedStateForToday(at: now), now: now)
        }
    }

    func changeDisciplineLevel(_ level: DisciplineLevel) {
        coordinator?.changeDisciplineLevel(level)
    }

    private func observeSystemInterruptions() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            let observedAt = Date()
            MainActor.assumeIsolated {
                self?.coordinator?.handleSystemSleep(now: observedAt)
                self?.localStatusPublisher.refreshForPlanChange()
            }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            let observedAt = Date()
            MainActor.assumeIsolated {
                self?.coordinator?.handleSystemWake(now: observedAt)
                self?.localStatusPublisher.refreshForPlanChange()
            }
        }

        NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.coordinator?.refreshWorkHistory() }
        }

        screenLockObserver = ScreenLockObserver { [weak self] isLocked, observedAt in
            guard let self else { return }
            if isLocked {
                coordinator?.handleScreenLock(now: observedAt)
            } else {
                coordinator?.handleScreenUnlock(now: observedAt)
            }
            localStatusPublisher.refreshForPlanChange()
        }
    }

    // MARK: - Break Progress

    private func startProgressTimer() {
        progressTimer = Task {
            while !Task.isCancelled {
                let now = Date()
                rolloverDailyStatsIfNeeded()
                recalculateProgress()
                updateMenuBarTimer(at: now)

                let pauseUpdateInterval = pausePresentation?.nextMenuBarUpdate(after: now)?.timeIntervalSinceNow
                let interval: Duration = if let pauseUpdateInterval {
                    .seconds(max(0.001, pauseUpdateInterval))
                } else if let remaining = nextBreakTime?.timeIntervalSinceNow,
                          menuBarTimerText != nil, remaining < 60 {
                    .seconds(1)
                } else {
                    .seconds(10)
                }
                try? await Task.sleep(for: interval, tolerance: interval == .seconds(10) ? .seconds(2) : .milliseconds(100))
                guard !Task.isCancelled else { break }
            }
        }
    }

    /// Clears the per-day counters once the calendar day changes. The coordinator owns the
    /// live statistics, so it rolls over first and reports back through `statisticsUpdated`;
    /// the local copy is only rolled directly when no coordinator is running.
    private func rolloverDailyStatsIfNeeded() {
        if let coordinator {
            coordinator.refreshDailyRollover()
        } else if todayStats.resetDailyIfNeeded(currentDate: Date()) {
            saveBreakTracking()
        }
    }

    private func updateMenuBarTimer(at now: Date = Date()) {
        refreshQuickActions()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let presentation = pausePresentation, !presentation.isPaused,
           presentation.menuBarDisplay(at: now, reduceMotion: reduceMotion) == nil {
            pausePresentation = nil
        }
        if let seconds = pausePresentation?.menuBarDisplay(at: now, reduceMotion: reduceMotion)?.countdownSeconds {
            menuBarTimerText = formatCountdown(secondsRemaining: TimeInterval(seconds))
            return
        }
        let remaining = nextBreakTime?.timeIntervalSinceNow ?? 0
        let showsExpiredCue = pausePresentation.map { !$0.isPaused } == true
        menuBarTimerText = formatMenuBarTimer(
            secondsRemaining: remaining,
            showFullTimer: showsExpiredCue || preferences.showFullWorkTimer,
            countdownMinutes: preferences.menuBarCountdownMinutes,
            isBreakActive: isBreakActive,
            isPaused: isPaused,
            hasScheduledBreak: nextBreakTime != nil,
            minuteSuffix: languageStore.string("m"),
            hourSuffix: languageStore.string("h")
        )
    }

    private func recalculateProgress() {
        if isPaused { return }
        breakProgress = calculateBreakProgress(
            scheduledAt: breakScheduledAt,
            nextBreak: nextBreakTime,
            isBreakActive: isBreakActive
        )
    }

    // MARK: - Onboarding

    func showOnboardingIfNeeded() {
        guard !hasCompletedOnboarding, onboardingWindow == nil else { return }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: OnboardingView.size.width, height: OnboardingView.size.height),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(
            rootView: LocalizedRoot(store: languageStore) {
                OnboardingView(scene: self.preferences.menuScene)
                    .environmentObject(self)
                    .environmentObject(self.permissionChecker)
            }
        )
        // The root has a fixed frame; without this SwiftUI resizes the window to each step.
        hostingView.sizingOptions = []
        window.contentView = hostingView
        window.center()

        // Closing means finished with nothing set up, so the window does not come back.
        let delegate = OnboardingWindowCloseDelegate { [weak self] in
            self?.completeOnboarding()
        }
        window.delegate = delegate
        onboardingWindowDelegate = delegate
        onboardingWindow = window

        window.makeKeyAndOrderFront(nil)
        policyBeforeOnboarding = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Stores what onboarding chose. The login item goes first: if it throws, nothing else is
    /// stored and the window stays, so a retry does not add a second schedule.
    func finishOnboarding(with choices: OnboardingChoices) throws {
        if choices.launchAtLogin {
            try LaunchAtLogin.set(true)
        }
        // `preferences` has no observer that saves it while Settings is closed.
        preferences.menuScene = choices.scene
        savePreferences()
        if let schedule = choices.schedule(named: languageStore.string("Work Hours")) {
            addSchedule(schedule)
        }
        completeOnboarding()
    }

    func completeOnboarding() {
        hasCompletedOnboarding = true
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        dismissOnboardingWindow()
    }

    /// Returns false when no onboarding window is up.
    func bringOnboardingForward() -> Bool {
        guard let window = onboardingWindow else { return false }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    private func dismissOnboardingWindow() {
        guard let window = onboardingWindow else { return }
        window.contentView = nil
        window.orderOut(nil)
        onboardingWindow = nil
        onboardingWindowDelegate = nil
        NSApp.setActivationPolicy(policyBeforeOnboarding)
    }
}
