import SwiftUI

/// A moved chat's "Handed off to …" line (``AgentHandoff``): the quiet words between two
/// hairlines, where the move happened, as the Mac's pane draws it.
struct HandoffDivider: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            hairline
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            hairline
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityIdentifier("chat.handoff")
    }

    private var hairline: some View {
        Rectangle()
            .fill(.separator)
            .frame(minWidth: 16, maxWidth: .infinity, minHeight: 1 / 3, maxHeight: 1 / 3)
    }
}
