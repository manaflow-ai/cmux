import SwiftUI

/// Direction 3's preserved receipt: the rows fold away and the rule keeps the total at its right
/// end, as a link to the whole ledger.
struct LabLedgerTotalLine: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    let compact: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let calls = LabFormat.calls(trace.toolSteps.count)
        HStack(spacing: 8) {
            Rectangle()
                .fill(LabPalette.hairline(for: colorScheme))
                .frame(height: 0.5)
            LabQuietButton(
                accessibilityLabel: "\(calls), show the turn's ledger",
                action: { anchor in store.inspect(trace.id, anchor: anchor) }
            ) { hovered in
                HStack(spacing: 4) {
                    Text(calls)
                    Text("·").foregroundStyle(.tertiary)
                    Text(LabFormat.seconds(trace.finalTotal))
                }
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(hovered ? .primary : .secondary)
                .underline(hovered)
                .fixedSize()
            }
        }
        .frame(maxWidth: compact ? .infinity : 360, alignment: .leading)
        .padding(.trailing, compact ? 18 : 0)
    }
}
