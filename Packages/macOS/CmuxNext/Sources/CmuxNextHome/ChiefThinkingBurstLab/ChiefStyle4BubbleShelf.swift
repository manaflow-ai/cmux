import MessagesLabHome
import SwiftUI

// Style 4 · Attached Bubble Header Strip.
//
// Chief's reply bubble appears the moment work starts, and its top is a shelf: the step names stream in
// left to right ("Memory · Workspaces · PR #78112") with the time at the end, and the bubble's body shows
// Chief's current thought in secondary text. When the answer lands, the same bubble keeps its place: the
// shelf folds into a one-line hairline header ("4 tools · 5.4s ⌄") above the answer. The header opens the
// shelf again as a step list inside the bubble; a step opens the glass trace panel.

/// The bubble while Chief holds or works. `namespace` carries it into the finished bubble.
struct BubbleShelfLive: View {
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let trace = store.activeTrace
        ShelfBubbleFrame(compact: compact) {
            HStack(spacing: 6) {
                LabBreathingDot(size: 6)
                names(trace)
                Spacer(minLength: 6)
                Text(store.liveElapsedText)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
        } content: {
            Text(bodyText(trace))
                .font(.system(size: compact ? 12 : 13))
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .id(bodyText(trace))
                .transition(reduceMotion ? .identity : .opacity)
        }
        .matchedGeometryEffect(id: trace.map { "shelf-\($0.id)" } ?? "shelf-hold", in: namespace)
        .animation(LabMotion.animation(LabMotion.swap, reduceMotion: reduceMotion), value: bodyText(trace))
        .animation(LabMotion.animation(LabMotion.settle, reduceMotion: reduceMotion), value: trace?.steps.count)
        .onTapGesture {
            if let trace { store.inspectTrace(trace.id) }
        }
        .help("Show every thought and tool call")
    }

    /// The streaming step names; the newest three, an older count before them.
    @ViewBuilder
    private func names(_ trace: LabTurnTrace?) -> some View {
        if let trace {
            let shown = Array(trace.steps.suffix(compact ? 2 : 3))
            let hidden = trace.steps.count - shown.count
            HStack(spacing: 4) {
                if hidden > 0 {
                    Text("+\(hidden)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .contentTransition(.numericText())
                }
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, step in
                    if index > 0 || hidden > 0 {
                        Text("·").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                    Text(step.shortName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(step.status == .running ? .primary : .secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(x: 6)))
                }
            }
        } else {
            Text(store.heldMessageCount > 1 ? "Waiting for more · \(store.heldMessageCount) held" : "Waiting for more")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func bodyText(_ trace: LabTurnTrace?) -> String {
        guard let trace else { return "Holding a moment in case you’re still typing." }
        if trace.messageCount > 1, trace.activeStep?.kind == .steer {
            return "Got your \(trace.messageCount) messages. Folding the new one into this answer."
        }
        return trace.currentThought
    }
}

/// The finished bubble: hairline header, then the answer. The header opens the step list in place.
struct BubbleShelfCompleted: View {
    let message: LabMessage
    let trace: LabTurnTrace
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var expanded: Bool { store.isExpanded(.bubbleShelf, trace.id) }

    var body: some View {
        let tools = trace.toolSteps.count
        ShelfBubbleFrame(compact: compact) {
            VStack(alignment: .leading, spacing: 0) {
                Button { store.toggleExpanded(.bubbleShelf, trace.id) } label: {
                    HStack(spacing: 4) {
                        Text("\(tools) \(tools == 1 ? "tool" : "tools") · \(trace.formattedDuration(at: trace.completedAt ?? store.now))")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        if trace.messageCount > 1 {
                            Text("· \(trace.messageCount) messages")
                                .font(.system(size: 10.5).monospacedDigit())
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    .foregroundStyle(.tertiary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel("\(tools) tool calls. \(expanded ? "Hide" : "Show") steps")

                if expanded {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(trace.steps) { step in
                            LabStepRow(step: step, compact: true) {
                                store.inspectTrace(trace.id, focusStep: step.id)
                            }
                        }
                    }
                    .padding(.top, 4)
                    .transition(reduceMotion ? .identity : .opacity)
                }
            }
        } content: {
            Text(message.text)
                .font(.system(size: compact ? 12.5 : 13.5))
                .lineSpacing(compact ? 1.5 : 2)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .matchedGeometryEffect(id: "shelf-\(trace.id)", in: namespace)
        .animation(LabMotion.animation(LabMotion.morph, reduceMotion: reduceMotion), value: expanded)
    }
}

/// Chief's bubble with a shelf on top: one rounded shape, the shelf a shade deeper, a hairline between.
/// The shelf sits inside the bubble's own corners, so nothing nests a second radius.
private struct ShelfBubbleFrame<ShelfContent: View, MainContent: View>: View {
    var compact: Bool = false
    @ViewBuilder let shelf: () -> ShelfContent
    @ViewBuilder let content: () -> MainContent
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 16 : 18, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            shelf()
                .padding(.horizontal, compact ? 11 : 13)
                .padding(.top, compact ? 6 : 7)
                .padding(.bottom, compact ? 5 : 6)
                .background(Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.03))
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
                .frame(height: 0.5)
            content()
                .padding(.horizontal, compact ? 11 : 13)
                .padding(.top, compact ? 6 : 7.5)
                .padding(.bottom, compact ? 7 : 8.5)
        }
        .background(shape.fill(LabPalette.incomingBubbleFill(for: colorScheme)))
        .clipShape(shape)
        .frame(maxWidth: compact ? .infinity : 460, alignment: .leading)
        .padding(.trailing, compact ? 12 : 80)
    }
}
