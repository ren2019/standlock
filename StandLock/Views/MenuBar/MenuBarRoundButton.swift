import AppKit
import SwiftUI

struct MenuBarRoundButton: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @EnvironmentObject private var languageStore: LanguageStore

    let title: LocalizedStringResource
    let symbol: String
    let round: UUID?
    let action: (UUID) -> Void

    init(_ title: LocalizedStringResource, symbol: String, round: UUID?, action: @escaping (UUID) -> Void) {
        self.title = title
        self.symbol = symbol
        self.round = round
        self.action = action
    }

    var body: some View {
        let label = languageStore.string(title)
        MenuBarPillLabel(label: Text(verbatim: label), symbol: symbol)
            .modifier(MenuBarPillAppearance())
            .accessibilityHidden(true)
            .overlay {
                RoundButtonControl(title: label, begin: { pressedAt in
                    round.flatMap { coordinator.beginRoundInteraction(target: $0, at: pressedAt) }
                }, activate: {
                    if let round { action(round) }
                })
            }
    }
}

private struct RoundButtonControl: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled

    let title: String
    let begin: (Date) -> (() -> Void)?
    let activate: () -> Void

    func makeNSView(context: Context) -> RoundTrackingButton {
        let button = RoundTrackingButton(frame: .zero)
        button.isTransparent = true
        button.sendAction(on: .leftMouseUp)
        button.target = button
        button.action = #selector(RoundTrackingButton.performRoundAction)
        return button
    }

    func updateNSView(_ button: RoundTrackingButton, context: Context) {
        button.isEnabled = isEnabled
        button.title = title
        button.begin = begin
        button.activate = activate
    }
}

private final class RoundTrackingButton: NSButton {
    var begin: ((Date) -> (() -> Void)?)?
    var activate: (() -> Void)?
    private var pressedAction: (() -> Void)?

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let now = Date()
        let uptime = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
        let pressedAt = event.timestamp > 0 ? now.addingTimeInterval(min(0, event.timestamp - uptime)) : now
        let finish = begin?(pressedAt)
        pressedAction = activate
        defer {
            pressedAction = nil
            finish?()
        }
        super.mouseDown(with: event)
    }

    @objc func performRoundAction() {
        (pressedAction ?? activate)?()
    }
}
