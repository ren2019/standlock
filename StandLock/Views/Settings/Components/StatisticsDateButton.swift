import SwiftUI

struct StatisticsDateButton<Label: View>: View {
    let isEnabled: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action, label: label)
            .buttonStyle(.plain)
            .focusable(isEnabled)
            .focused($isFocused)
            .keyboardShortcut(isFocused ? KeyboardShortcut(.space, modifiers: []) : nil)
            .disabled(!isEnabled)
    }
}
