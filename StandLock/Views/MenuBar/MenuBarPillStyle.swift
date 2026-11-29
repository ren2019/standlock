import SwiftUI

/// A compact action in the panel's bottom row.
struct MenuBarPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(MenuBarPillAppearance())
    }
}

struct MenuBarPillAppearance: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .foregroundStyle(.primary)
            .opacity(isEnabled ? 1 : 0.4)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.primary.opacity(isHovered && isEnabled ? 0.12 : 0.07))
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
            .onHover { isHovered = $0 }
    }
}

/// A pill's glyph and title. The glyph is decoration: the button reads as its title alone.
struct MenuBarPillLabel: View {
    let title: Text
    let symbol: String

    init(_ title: LocalizedStringKey, symbol: String) {
        self.init(label: Text(title), symbol: symbol)
    }

    init(label: Text, symbol: String) {
        self.title = label
        self.symbol = symbol
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            title
                .font(.callout)
                .lineLimit(1)
        }
    }
}
