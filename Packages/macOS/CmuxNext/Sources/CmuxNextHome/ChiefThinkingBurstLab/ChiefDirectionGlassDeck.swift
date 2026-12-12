import SwiftUI

/// Direction 2: each step glides onto a tight deck of glass strips. The newest card shows its two
/// lines; the two before it tuck behind, narrower and higher. The deck keeps one height, so the
/// transcript never moves while the cards change.
struct LabGlassDeck: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    let compact: Bool
    @State private var anchor = LabAnchorBox()

    private static let cardHeight: CGFloat = 44
    private static let peek: CGFloat = 6
    private static let depthShown = 3

    var body: some View {
        let cards = Array(trace.steps.suffix(Self.depthShown))
        let firstIndex = trace.steps.count - cards.count
        Button {
            store.inspect(trace.id, step: cards.last?.id, anchor: anchor.screenRect)
        } label: {
            ZStack(alignment: .bottom) {
                ForEach(Array(cards.enumerated()), id: \.element.id) { index, step in
                    let depth = cards.count - 1 - index
                    LabDeckCard(store: store, step: step, depth: depth)
                        .scaleEffect(1 - CGFloat(depth) * 0.05, anchor: .top)
                        .offset(y: -CGFloat(depth) * Self.peek)
                        // A step keeps its place in the stack for life, also while it leaves.
                        .zIndex(Double(firstIndex + index))
                        .transition(.asymmetric(
                            insertion: .offset(y: 16).combined(with: .opacity),
                            removal: .opacity
                        ))
                }
            }
            .frame(height: Self.cardHeight + CGFloat(Self.depthShown - 1) * Self.peek, alignment: .bottom)
            .background(LabAnchorProbe(box: anchor).allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(LabPressStyle())
        .focusEffectDisabled()
        .accessibilityLabel("\(cards.last?.title ?? "Working"), show the turn's trace")
        .frame(maxWidth: compact ? .infinity : 340, alignment: .leading)
        .padding(.trailing, compact ? 18 : 0)
    }
}

private struct LabDeckCard: View {
    let store: ChiefThinkingBurstLabStore
    let step: LabTraceStep
    /// 0 is the front card.
    let depth: Int
    @Environment(\.colorScheme) private var colorScheme

    private var detail: String {
        switch step.kind {
        case .steer, .replan: step.input
        case .listen: step.input
        default: step.toolName
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: step.kind.symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(step.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 6)
            LabStepDuration(store: store, step: step)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        // A tucked card is a strip: its text would only clutter the card in front.
        .opacity(depth == 0 ? 1 : 0)
        .padding(.horizontal, 10)
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .labGlass(cornerRadius: 12)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LabPalette.canvas(for: colorScheme).opacity(depth == 0 ? 0 : (depth == 1 ? 0.32 : 0.58)))
                .allowsHitTesting(false)
        )
    }
}

/// Direction 2's preserved receipt: the deck folds into one hairline pill above the reply.
struct LabDeckSummaryPill: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let steps = LabFormat.steps(trace.toolSteps.count)
        LabQuietButton(
            accessibilityLabel: "\(steps), show the turn's trace",
            action: { anchor in store.inspect(trace.id, anchor: anchor) }
        ) { hovered in
            HStack(spacing: 5) {
                Text(steps)
                Text("·").foregroundStyle(.tertiary)
                Text(LabFormat.seconds(trace.finalTotal))
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 10.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(hovered ? .primary : .secondary)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .overlay(Capsule(style: .continuous).strokeBorder(LabPalette.hairline(for: colorScheme), lineWidth: 0.5))
        }
    }
}
