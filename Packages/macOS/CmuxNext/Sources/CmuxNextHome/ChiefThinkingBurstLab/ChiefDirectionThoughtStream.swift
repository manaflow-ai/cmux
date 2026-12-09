import SwiftUI

/// Direction 4, built around the burst: a connector ties the burst's bubbles together and each
/// node fills as Chief absorbs its message. Under it, a stage rail (`Absorbed 3 → Planning →
/// Running Codex`), one sentence of Chief's reasoning as it streams, and a pill per tool call.
struct LabThoughtStream: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabStageRail(trace: trace, flash: store.foldFlash, compact: compact)
            LabStreamingSentence(text: trace.thought, compact: compact)
            if !trace.toolSteps.isEmpty {
                pills
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: compact ? .infinity : 440, alignment: .leading)
        .padding(.trailing, compact ? 10 : 0)
    }

    private var pills: some View {
        let tools = trace.toolSteps
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                ForEach(tools) { LabToolPill(store: store, traceID: trace.id, step: $0) }
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    ForEach(tools.prefix(2)) { LabToolPill(store: store, traceID: trace.id, step: $0) }
                }
                HStack(spacing: 5) {
                    ForEach(tools.dropFirst(2)) { LabToolPill(store: store, traceID: trace.id, step: $0) }
                }
            }
        }
    }
}

/// The burst's connector beside one bubble: the line to the bubbles above and below, and the
/// bubble's node, hollow until Chief has absorbed the message.
struct LabBurstConnector: View {
    let isFirst: Bool
    let isLast: Bool
    let isAbsorbed: Bool
    /// The node's centre, from the row's top: the middle of the bubble's first line.
    let nodeY: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let line = Color.primary.opacity(0.2)
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(isFirst ? Color.clear : line)
                    .frame(width: 1, height: nodeY)
                Rectangle()
                    .fill(isLast ? Color.clear : line)
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)
            }
            Circle()
                .fill(isAbsorbed ? Color.primary.opacity(0.55) : LabPalette.canvas(for: colorScheme))
                .overlay(Circle().strokeBorder(Color.primary.opacity(isAbsorbed ? 0 : 0.38), lineWidth: 1))
                .frame(width: 6, height: 6)
                .padding(.top, nodeY - 3)
        }
        .frame(width: 6)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityHidden(true)
    }
}

/// Direction 4's preserved receipt: one quiet line above the reply.
struct LabStreamSummaryLine: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    let compact: Bool

    var body: some View {
        let count = trace.absorbedCount
        let absorbed = compact ? "Absorbed \(count)" : (count == 1 ? "Absorbed 1 message" : "Absorbed \(count) messages")
        let calls = LabFormat.calls(trace.toolSteps.count)
        LabQuietButton(
            accessibilityLabel: "\(absorbed), \(calls), show the turn's trace",
            action: { anchor in store.inspect(trace.id, anchor: anchor) }
        ) { hovered in
            HStack(spacing: 4) {
                Text(absorbed)
                Text("·").foregroundStyle(.tertiary)
                Text(calls)
                Text("·").foregroundStyle(.tertiary)
                Text(LabFormat.seconds(trace.finalTotal))
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 10.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(hovered ? .primary : .secondary)
            .frame(height: 16)
        }
    }
}
