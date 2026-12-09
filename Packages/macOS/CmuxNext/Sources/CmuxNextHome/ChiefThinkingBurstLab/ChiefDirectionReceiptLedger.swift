import SwiftUI

/// Direction 3: a small ledger between the burst and the reply. One row per step, the target on
/// the left, the time on the right in fixed-width digits, joined by a dotted leader. No icons,
/// no fills: type and a hairline rule only.
struct LabReceiptLedger: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    let compact: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(LabPalette.hairline(for: colorScheme))
                .frame(height: 0.5)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(trace.steps) { step in
                    LabLedgerRow(store: store, traceID: trace.id, step: step)
                        .transition(.opacity.combined(with: .offset(y: 5)))
                }
            }
            .padding(.vertical, 3)
        }
        .frame(maxWidth: compact ? .infinity : 360, alignment: .leading)
        .padding(.trailing, compact ? 18 : 0)
    }
}

struct LabLedgerRow: View {
    let store: ChiefThinkingBurstLabStore
    let traceID: UUID
    let step: LabTraceStep
    @State private var hovered = false
    @State private var anchor = LabAnchorBox()

    private var isRunning: Bool { step.status == .running }

    var body: some View {
        Button {
            store.inspect(traceID, step: step.id, anchor: anchor.screenRect)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(step.ledgerLabel)
                    .foregroundStyle(isRunning || hovered ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                LabLeader()
                Group {
                    if step.kind == .steer {
                        Text("folded")
                    } else {
                        LabStepDuration(store: store, step: step)
                    }
                }
                .foregroundStyle(isRunning ? .secondary : .tertiary)
                .fixedSize()
            }
            .font(.system(size: 11.5))
            .monospacedDigit()
            .frame(height: 19)
            .background(LabAnchorProbe(box: anchor).allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovered = $0 }
        .accessibilityLabel("\(step.title), show arguments and output")
    }
}

/// The dotted leader of a ledger row: it carries the eye from the label to its time.
struct LabLeader: View {
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                path.move(to: CGPoint(x: 1, y: 0.5))
                path.addLine(to: CGPoint(x: max(1, geometry.size.width - 1), y: 0.5))
            }
            .stroke(Color.primary.opacity(0.24), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [0.01, 4]))
        }
        .frame(height: 1)
        .frame(minWidth: 10)
        .accessibilityHidden(true)
    }
}
