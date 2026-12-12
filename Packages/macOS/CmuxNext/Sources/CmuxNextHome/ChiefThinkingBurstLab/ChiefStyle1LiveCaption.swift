import MessagesLabHome
import SwiftUI

// Style 1 · iMessage Live Caption + Glass Trace.
//
// No box, no pill: while Chief works, one line of caption text sits where Messages writes "Delivered",
// under the person's last bubble ("Read 3 · Checking PR #78112 · 2.4s ⌄"). It is the receipt itself, so
// the person's eye is already there after Enter. A click opens the floating glass trace panel. When the
// reply lands, the caption leaves and a smaller receipt ("4 tools · 5.4s") sits under Chief's bubble.

/// The caption under the person's last bubble while Chief holds, thinks or runs tools.
struct LiveCaptionView: View {
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LabQuietButton(action: { inspect() }) { hovered in
            HStack(spacing: 4) {
                if let lead = leadText {
                    Text(lead)
                        .font(.system(size: compact ? 10.5 : 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                    dot
                }
                Text(store.liveHeadline)
                    .font(.system(size: compact ? 10.5 : 11, weight: .medium))
                    .foregroundStyle(hovered ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .id(store.liveHeadline)
                    .transition(reduceMotion ? .identity : .opacity)
                dot
                Text(store.liveElapsedText)
                    .font(.system(size: compact ? 10.5 : 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize()
                if store.activeTrace != nil {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(hovered ? .secondary : .tertiary)
                }
            }
            .padding(.trailing, 4)
            .padding(.vertical, 1)
        }
        .animation(LabMotion.animation(LabMotion.swap, reduceMotion: reduceMotion), value: store.liveHeadline)
        .animation(LabMotion.animation(LabMotion.settle, reduceMotion: reduceMotion), value: leadText)
        .help("Show every thought and tool call")
        .accessibilityLabel("Chief is working: \(store.liveHeadline). Show trace")
    }

    /// "Read 3" once Chief took more than one message; "3 held" while it waits for more.
    private var leadText: String? {
        if store.isCoalescing {
            let held = store.heldMessageCount
            return held > 1 ? "\(held) held" : nil
        }
        guard let trace = store.activeTrace, trace.messageCount > 1 else { return nil }
        return "Read \(trace.messageCount)"
    }

    private var dot: some View {
        Text("·").font(.system(size: compact ? 10.5 : 11)).foregroundStyle(.tertiary)
    }

    private func inspect() {
        guard let trace = store.activeTrace else { return }
        store.inspectTrace(trace.id)
    }
}

/// The micro-receipt under Chief's finished reply: "4 tools · 5.4s ⌄". A click opens the trace panel.
struct LiveCaptionReceipt: View {
    let trace: LabTurnTrace
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false

    var body: some View {
        let tools = trace.toolSteps.count
        LabQuietButton(action: { store.inspectTrace(trace.id) }) { hovered in
            HStack(spacing: 4) {
                Text("\(tools) \(tools == 1 ? "tool" : "tools") · \(trace.formattedDuration(at: trace.completedAt ?? store.now))")
                    .font(.system(size: compact ? 10 : 10.5, weight: .medium).monospacedDigit())
                if trace.messageCount > 1 {
                    Text("· \(trace.messageCount) messages")
                        .font(.system(size: compact ? 10 : 10.5).monospacedDigit())
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .foregroundStyle(hovered ? .secondary : .tertiary)
            .padding(.leading, 4)
            .padding(.vertical, 1)
        }
        .help("Show this reply’s thoughts and tool calls")
        .accessibilityLabel("\(tools) tool calls. Show trace")
    }
}
