import Foundation

@MainActor
final class ScreenLockObserver: NSObject {
    private static let locked = Notification.Name("com.apple.screenIsLocked")
    private static let unlocked = Notification.Name("com.apple.screenIsUnlocked")

    private let center = DistributedNotificationCenter.default()
    private let receive: (Bool, Date) -> Void

    init(receive: @escaping (Bool, Date) -> Void) {
        self.receive = receive
        super.init()
        // AppKit suspends ordinary distributed notifications while the app is inactive.
        center.addObserver(self, selector: #selector(handle), name: Self.locked, object: nil,
                           suspensionBehavior: .deliverImmediately)
        center.addObserver(self, selector: #selector(handle), name: Self.unlocked, object: nil,
                           suspensionBehavior: .deliverImmediately)
    }

    deinit {
        center.removeObserver(self)
    }

    @objc private func handle(_ notification: Notification) {
        receive(notification.name == Self.locked, Date())
    }
}
