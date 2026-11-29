import SwiftUI

struct StatisticsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SettingsTokens.cardRadius)
        VStack(alignment: .leading, spacing: 10) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.28), in: shape)
        .overlay(shape.strokeBorder(.secondary.opacity(0.14)).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
    }
}
