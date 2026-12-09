import SwiftUI

/// Direction 5, the least on screen: Chief's typing bubble with one small glass badge beside it
/// (`Thinking · 3`). The badge adds no height to the transcript; a click slides the whole trace
/// out as a drawer on the window's edge.
struct LabWhisperLive: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    let compact: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            LabTypingDots(compact: compact)
            LabWhisperBadge(store: store, trace: trace, isLive: true, compact: compact)
            Spacer(minLength: 0)
        }
    }
}

/// The badge beside the typing bubble while Chief works, and beside the reply's lower edge after.
struct LabWhisperBadge: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    let isLive: Bool
    let compact: Bool

    private var word: String? {
        guard isLive else { return compact ? nil : "Thought" }
        if let flash = store.foldFlash { return flash.isReplan ? "Replanned" : "Folded in" }
        if trace.isListening { return "Listening" }
        return trace.runningStep?.kind.isToolCall == true ? "Working" : "Thinking"
    }

    var body: some View {
        let count = isLive && trace.isListening ? trace.absorbedCount : trace.toolSteps.count
        LabQuietButton(
            accessibilityLabel: "\(word ?? "Thought"), \(LabFormat.calls(trace.toolSteps.count)), open the trace drawer",
            action: { _ in store.inspect(trace.id, drawer: true) }
        ) { hovered in
            HStack(spacing: 4) {
                if let word {
                    Text(word)
                        .id(word)
                        .transition(.labRoll)
                    if count > 0 {
                        Text("·").foregroundStyle(.tertiary)
                    }
                }
                if count > 0 {
                    Text("\(count)")
                        .contentTransition(.numericText())
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 10.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(isLive || hovered ? .primary : .secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .clipShape(Capsule(style: .continuous))
            .contentShape(Capsule(style: .continuous))
            .labGlass(interactive: true)
        }
        .fixedSize()
    }
}

/// Chief's typing bubble: three dots, one brighter in turn. Under Reduce Motion they hold still.
private struct LabTypingDots: View {
    let compact: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.32)) { context in
            let phase = reduceMotion ? 1 : Int(context.date.timeIntervalSinceReferenceDate / 0.32) % 3
            HStack(spacing: 3.5) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(Color.primary.opacity(index == phase ? 0.62 : 0.26))
                        .frame(width: 5.5, height: 5.5)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: phase)
        }
        .padding(.horizontal, 11)
        .frame(height: compact ? 28 : 32)
        .background(
            RoundedRectangle(cornerRadius: compact ? 14 : 16, style: .continuous)
                .fill(LabPalette.incomingBubbleFill(for: colorScheme))
        )
        .accessibilityLabel("Chief is typing")
    }
}
