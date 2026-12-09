import SwiftUI

/// A burst of the person's bubbles: 2pt apart, each in the transcript the frame Enter is pressed.
struct LabUserCluster: View {
    let direction: LabDirection
    let cluster: LabCluster
    let compact: Bool

    /// The thought stream ties a burst of two or more together with its connector.
    private var showsConnector: Bool {
        direction == .thoughtStream && cluster.messages.count > 1
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ForEach(Array(cluster.messages.enumerated()), id: \.element.id) { index, message in
                bubble(message, index: index)
                    .transition(.labSend)
            }
            Text(direction == .thoughtStream ? cluster.absorbedReceipt : cluster.receipt)
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .contentTransition(.numericText())
                .padding(.top, 4)
                .padding(.trailing, showsConnector ? 14 : 3)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder
    private func bubble(_ message: LabMessage, index: Int) -> some View {
        let gap: CGFloat = index == 0 ? 0 : 2
        let row = HStack(spacing: 0) {
            Spacer(minLength: compact ? 30 : 110)
            LabBubble(text: message.text, role: .user, compact: compact)
        }
        .padding(.top, gap)
        if showsConnector {
            row
                .padding(.trailing, 14)
                .overlay(alignment: .trailing) {
                    LabBurstConnector(
                        isFirst: index == 0,
                        isLast: index == cluster.messages.count - 1,
                        isAbsorbed: message.delivery != .holding && message.delivery != .queued,
                        nodeY: gap + (compact ? 14 : 16.5)
                    )
                }
        } else {
            row
        }
    }
}

struct LabBubble: View {
    let text: String
    let role: LabMessageRole
    let compact: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .font(.system(size: compact ? 12.5 : 13.5))
            .lineSpacing(compact ? 1.5 : 2)
            .foregroundStyle(role == .user ? Color.white : Color.primary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, compact ? 10.5 : 13)
            .padding(.vertical, compact ? 6.5 : 8)
            .background(
                RoundedRectangle(cornerRadius: compact ? 15 : 17, style: .continuous)
                    .fill(role == .user ? LabPalette.iMessageBlue : LabPalette.incomingBubbleFill(for: colorScheme))
            )
    }
}
