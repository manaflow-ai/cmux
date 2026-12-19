import MessagesLabHome
import SwiftUI

// Style 3 · Margin Rail Timeline.
//
// Chief's bubbles stay exactly as they are. The turn lives in the left margin: a 2pt rail with one node
// per step (tool calls numbered, thoughts a small dot, a folded note an arrow). While Chief works, each
// node carries its step name beside it, and the rail grows down one node at a time. Once the reply
// lands, the rail moves beside the bubble and drops its labels; hovering a node blooms a popover with
// that call's input and output, and a click opens the glass trace panel on it.

/// Width of the margin the rail sits in. Chief rows of every kind leave it, so bubbles stay aligned.
let marginRailGutter: CGFloat = 14

/// The live rail with its labels.
struct MarginRailLive: View {
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.isCoalescing {
                railRow(isFirst: true, isLast: true) {
                    MarginRailHollowNode()
                } label: {
                    holdLabel
                }
            } else if let trace = store.activeTrace {
                let steps = trace.steps
                ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                    railRow(isFirst: index == 0, isLast: index == steps.count - 1) {
                        MarginRailNode(step: step, number: number(of: step, in: trace))
                    } label: {
                        LabQuietButton(action: { store.inspectTrace(trace.id, focusStep: step.id) }) { hovered in
                            HStack(spacing: 5) {
                                Text(step.title)
                                    .font(.system(size: compact ? 11 : 11.5, weight: step.status == .running ? .medium : .regular))
                                    .foregroundStyle(step.status == .running || hovered ? .primary : .secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text(step.durationText)
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .fixedSize()
                            }
                        }
                    }
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -4)))
                }
            }
        }
        .animation(LabMotion.animation(LabMotion.settle, reduceMotion: reduceMotion), value: store.activeTrace?.steps.count)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var holdLabel: some View {
        HStack(spacing: 5) {
            Text(store.heldMessageCount > 1 ? "Waiting for more · \(store.heldMessageCount) held" : "Waiting for more")
                .font(.system(size: compact ? 11 : 11.5))
                .foregroundStyle(.secondary)
            Text(store.liveElapsedText)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .fixedSize()
        }
    }

    /// One rail row: node column with a continuous 2pt line, then the label.
    private func railRow<Node: View, RowLabel: View>(
        isFirst: Bool, isLast: Bool,
        @ViewBuilder node: () -> Node,
        @ViewBuilder label: () -> RowLabel
    ) -> some View {
        HStack(alignment: .top, spacing: 7) {
            ZStack(alignment: .top) {
                MarginRailLine()
                    .padding(.top, isFirst ? 7 : 0)
                    .padding(.bottom, isLast ? 7 : 0)
                node()
                    .padding(.top, 2)
            }
            .frame(width: marginRailGutter)
            label()
                .padding(.vertical, 1.5)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The rail beside a finished reply: nodes only, spread along the bubble's height.
struct MarginRailBeside<Bubble: View>: View {
    let trace: LabTurnTrace
    let store: ChiefThinkingBurstLabStore
    @ViewBuilder let bubble: () -> Bubble

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ZStack(alignment: .top) {
                MarginRailLine()
                    .padding(.vertical, 6)
                VStack(spacing: 3) {
                    ForEach(Array(trace.steps.enumerated()), id: \.element.id) { index, step in
                        if index > 0 { Spacer(minLength: 0) }
                        MarginRailBloomingNode(trace: trace, step: step, number: number(of: step, in: trace), store: store)
                    }
                }
                .padding(.vertical, 1)
            }
            .frame(width: marginRailGutter)
            bubble()
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Tool calls are numbered 1, 2, 3 in the order they ran; thoughts and notes carry no number.
private func number(of step: LabTraceStep, in trace: LabTurnTrace) -> Int? {
    guard step.kind.isToolCall else { return nil }
    let tools = trace.steps.filter(\.kind.isToolCall)
    return tools.firstIndex(where: { $0.id == step.id }).map { $0 + 1 }
}

private struct MarginRailLine: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 2)
            .frame(maxHeight: .infinity)
            .accessibilityHidden(true)
    }
}

private struct MarginRailHollowNode: View {
    var body: some View {
        LabBreathingDot(size: 8)
            .frame(width: 12, height: 12)
    }
}

/// A node: a numbered 12pt disc for a tool call, a 6pt dot for a thought, an arrow for a folded note.
private struct MarginRailNode: View {
    let step: LabTraceStep
    let number: Int?
    var highlighted: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            if step.status == .running {
                Circle()
                    .fill(LabPalette.windowCanvas(for: colorScheme))
                    .frame(width: 12, height: 12)
                Circle()
                    .strokeBorder(Color.primary.opacity(0.55), lineWidth: 1.5)
                    .frame(width: 12, height: 12)
                LabBreathingDot(size: 4)
            } else if step.kind == .steer {
                Circle()
                    .fill(LabPalette.windowCanvas(for: colorScheme))
                    .frame(width: 12, height: 12)
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.secondary)
            } else if let number {
                Circle()
                    .fill(nodeFill)
                    .frame(width: 12, height: 12)
                Text("\(number)")
                    .font(.system(size: 7.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(highlighted ? .primary : .secondary)
            } else {
                Circle()
                    .fill(Color.primary.opacity(highlighted ? 0.6 : 0.3))
                    .frame(width: 6, height: 6)
                    .frame(width: 12, height: 12)
            }
        }
        .frame(width: 12, height: 12)
    }

    /// Opaque greys, so the rail line does not show through the disc.
    private var nodeFill: Color {
        if highlighted {
            return colorScheme == .dark ? Color(white: 0.34) : Color(white: 0.82)
        }
        return colorScheme == .dark ? Color(white: 0.23) : Color(white: 0.9)
    }
}

/// A finished node: hover blooms the call's input and output, click opens the trace panel on it.
private struct MarginRailBloomingNode: View {
    let trace: LabTurnTrace
    let step: LabTraceStep
    let number: Int?
    let store: ChiefThinkingBurstLabStore
    @State private var hovering = false
    @State private var bloom = false

    var body: some View {
        Button {
            bloom = false
            store.inspectTrace(trace.id, focusStep: step.id)
        } label: {
            MarginRailNode(step: step, number: number, highlighted: hovering)
                .scaleEffect(hovering ? 1.15 : 1)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .frame(width: marginRailGutter, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { inside in
            hovering = inside
            bloom = inside
        }
        .popover(isPresented: $bloom, arrowEdge: .trailing) {
            MarginRailBloom(step: step, number: number)
        }
        .accessibilityLabel("\(step.title). Show input and output")
    }
}

/// What a node blooms into: the call, its input and its output.
private struct MarginRailBloom: View {
    let step: LabTraceStep
    let number: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let number {
                    Text("\(number)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(step.title)
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 8)
                Text(step.durationText)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(step.toolName)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            if let thought = step.thoughtDetail {
                Text(thought)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            block("Input", step.inputPreview)
            block("Output", step.outputPreview)
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
    }

    private func block(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
