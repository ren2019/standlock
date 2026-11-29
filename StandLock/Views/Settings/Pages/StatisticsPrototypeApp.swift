#if STANDLOCK_STATISTICS_PROTOTYPE
import SwiftUI
@preconcurrency import Sparkle

@main
struct StatisticsPrototypeApp: App {
    @StateObject private var coordinator: AppCoordinator
    private let updater = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
    )
    @StateObject private var updateObserver = UpdateObserver()

    init() {
        UserDefaults.standard.register(defaults: ["hasCompletedOnboarding": true, "appLanguage": "zh-Hans", "appTheme": "light"])
        _coordinator = StateObject(wrappedValue: Self.makeCoordinator())
    }

    private static func makeCoordinator() -> AppCoordinator {
        let coordinator = AppCoordinator()
        coordinator.settingsNavigation.select(.statistics)
        return coordinator
    }

    var body: some Scene {
        Window("StandLock 统计预览", id: "statistics-prototype-review") {
            LocalizedRoot(store: coordinator.languageStore) {
                SettingsView(navigation: coordinator.settingsNavigation, coordinator: coordinator, updater: updater.updater)
                    .environmentObject(coordinator)
                    .environmentObject(coordinator.permissionChecker)
                    .environmentObject(coordinator.themeStore)
                    .environmentObject(updateObserver)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1130, height: 680)
        .windowResizability(.contentMinSize)
    }
}
#endif
