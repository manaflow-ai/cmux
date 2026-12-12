import AppKit
import SwiftUI

/// The composer: a bare `NSTextView` (no focus ring), so Enter sends and clears in the same event
/// and the field keeps the keyboard through a burst.
struct ChiefBurstComposerView: View {
    let store: ChiefThinkingBurstLabStore
    @Environment(\.colorScheme) private var colorScheme
    /// The field's height: one line when empty, the text's height up to four lines.
    @State private var fieldHeight: CGFloat = BurstNSTextViewField.lineHeight

    private var canSend: Bool {
        !store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // The hint row keeps its height in every state: the composer never moves.
            HStack(spacing: 7) {
                Text(hint)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let deadline = store.holdDeadline {
                    LabHoldDrain(deadline: deadline)
                        .id(deadline)
                }
            }
            .frame(height: 14)
            .padding(.horizontal, 14)

            HStack(alignment: .bottom, spacing: 6) {
                ZStack(alignment: .leading) {
                    if store.composerText.isEmpty {
                        Text("Message Chief")
                            .font(.system(size: 13.5))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 4)
                            .allowsHitTesting(false)
                    }
                    BurstNSTextViewField(
                        text: Binding(
                            get: { store.composerText },
                            set: { store.composerTextDidChange($0) }
                        ),
                        onSubmit: { store.sendDraft() },
                        onHeight: { fieldHeight = $0 }
                    )
                    .frame(height: fieldHeight)
                }
                .padding(.leading, 10)
                .padding(.vertical, 8)

                Button {
                    store.sendDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(canSend ? Color.white : Color.secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle().fill(canSend ? LabPalette.iMessageBlue : LabPalette.subtleSurface(for: colorScheme))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(LabPressStyle())
                .focusEffectDisabled()
                .disabled(!canSend)
                .padding(.trailing, 5)
                .padding(.bottom, 5)
                .accessibilityLabel("Send message")
            }
            // 18 outside, 5 of padding, a 13 radius send button: the corners stay concentric.
            .labGlass(cornerRadius: 18, interactive: false)
        }
    }

    private var hint: String {
        if store.isHolding {
            let count = store.activeTrace?.absorbedCount ?? 1
            return count == 1 ? "Holding 1 message. The turn starts when you pause."
                              : "Holding \(count) messages. The turn starts when you pause."
        }
        return store.activeTrace == nil ? store.burstMode.idleHint : store.burstMode.workingHint
    }
}

/// The 800ms hold as a draining hairline: time, so it moves at a constant speed.
struct LabHoldDrain: View {
    let deadline: Date
    @State private var drained = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Capsule()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 44, height: 2)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.55))
                    .frame(width: 44, height: 2)
                    .scaleEffect(x: drained ? 0 : 1, y: 1, anchor: .leading)
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: max(0.05, deadline.timeIntervalSinceNow))) {
                    drained = true
                }
            }
            .accessibilityHidden(true)
    }
}
