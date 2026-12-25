import MessagesLabHome
import SwiftUI

// MARK: - Bubbles

/// A message bubble. Person bubbles in a burst cluster with 2pt gaps and tighten the corners they share,
/// as Messages does; Chief bubbles keep four round corners.
struct LabBubble: View {
    let text: String
    let role: LabMessageRole
    var compact: Bool = false
    /// Another bubble of the same burst sits above / below this one.
    var joinsAbove: Bool = false
    var joinsBelow: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    private var radius: CGFloat { compact ? 16 : 18 }

    var body: some View {
        Text(text)
            .font(.system(size: compact ? 12.5 : 13.5))
            .lineSpacing(compact ? 1.5 : 2)
            .foregroundStyle(role == .user ? Color.white : Color.primary)
            .textSelection(.enabled)
            .padding(.horizontal, compact ? 11 : 13)
            .padding(.vertical, compact ? 7 : 8.5)
            .background(shape.fill(role == .user ? LabPalette.iMessageBlue : LabPalette.incomingBubbleFill(for: colorScheme)))
    }

    private var shape: UnevenRoundedRectangle {
        let tight: CGFloat = 5
        if role == .user {
            return UnevenRoundedRectangle(
                topLeadingRadius: radius,
                bottomLeadingRadius: radius,
                bottomTrailingRadius: joinsBelow ? tight : radius,
                topTrailingRadius: joinsAbove ? tight : radius,
                style: .continuous
            )
        }
        return UnevenRoundedRectangle(
            topLeadingRadius: radius, bottomLeadingRadius: radius,
            bottomTrailingRadius: radius, topTrailingRadius: radius,
            style: .continuous
        )
    }
}

// MARK: - Delivery receipt under the person's last bubble

struct LabDeliveryReceipt: View {
    let state: LabDeliveryState
    var compact: Bool = false

    var body: some View {
        Text(state.label)
            .font(.system(size: compact ? 10 : 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(state == .foldedIntoReply || state == .triggeredReplan ? .secondary : .tertiary)
            .contentTransition(.opacity)
            .padding(.trailing, 4)
    }
}

// MARK: - Quiet text button (receipts, links)

/// Text that opens something: secondary at rest, primary on hover, no chrome.
struct LabQuietButton<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let label: (_ hovered: Bool) -> Content
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label(isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChiefTactileButtonStyle())
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
    }
}
