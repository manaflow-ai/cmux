import SwiftUI

struct LabStageRail: View {
    let trace: LabTurnTrace
    let flash: LabFoldFlash?
    let compact: Bool

    private struct Stage: Identifiable {
        /// The stage's place in the rail, the same while its text changes.
        var id: String
        var text: String
        var isCurrent: Bool
        /// A stage whose text rolls when it changes (the tool in progress).
        var rolls: Bool
    }

    private var stages: [Stage] {
        let count = trace.absorbedCount
        if trace.isListening {
            return [Stage(id: "listening", text: count == 1 ? "Listening · 1 message" : "Listening · \(count) messages", isCurrent: true, rolls: false)]
        }
        let running = trace.runningStep
        let absorbed = compact ? "Absorbed \(count)" : (count == 1 ? "Absorbed 1 message" : "Absorbed \(count) messages")
        var list = [Stage(id: "absorbed", text: absorbed, isCurrent: false, rolls: false)]
        if let plan = trace.steps.last(where: { $0.kind == .thought }) {
            list.append(Stage(id: "plan", text: plan.stageLabel, isCurrent: running?.kind == .thought, rolls: false))
        }
        if let flash {
            list.append(Stage(id: "tool", text: flash.isReplan ? "Replanned" : "Folded in \(flash.count)", isCurrent: true, rolls: true))
        } else if let tool = trace.toolSteps.last {
            list.append(Stage(id: "tool", text: tool.stageLabel, isCurrent: running?.kind.isToolCall == true, rolls: true))
        }
        return list
    }

    var body: some View {
        HStack(spacing: 5) {
            let stages = stages
            ForEach(stages) { stage in
                if stage.id != stages.first?.id {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                Text(stage.text)
                    .foregroundStyle(stage.isCurrent ? .primary : .secondary)
                    .lineLimit(1)
                    .contentTransition(.numericText())
                    .id(stage.rolls ? stage.text : stage.id)
                    .transition(.labRoll)
            }
        }
        .font(.system(size: 10.5, weight: .medium))
        .monospacedDigit()
        .frame(height: 14)
    }
}

/// One sentence of Chief's reasoning, revealed as it streams. The whole sentence is laid out from
/// the first frame and the part not yet streamed is clear, so no word jumps to the next line.
struct LabStreamingSentence: View {
    let text: String
    let compact: Bool
    @State private var visible = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var revealed: AttributedString {
        var attributed = AttributedString(text)
        if visible < text.count {
            let start = attributed.index(attributed.startIndex, offsetByCharacters: max(0, visible))
            attributed[start...].swiftUI.foregroundColor = Color.clear
        }
        return attributed
    }

    var body: some View {
        Text(revealed)
            .font(.system(size: compact ? 12 : 13))
            .lineSpacing(1.5)
            .foregroundStyle(Color.primary.opacity(0.86))
            .lineLimit(2)
            // Two lines are kept from the start: a longer sentence never moves the pills.
            .frame(maxWidth: .infinity, minHeight: compact ? 32 : 35, alignment: .topLeading)
            .accessibilityLabel(text)
            .task(id: text) {
                let total = text.count
                guard !reduceMotion else {
                    visible = total
                    return
                }
                visible = 0
                while visible < total {
                    visible = min(total, visible + 3)
                    try? await Task.sleep(for: .milliseconds(16))
                    if Task.isCancelled { return }
                }
            }
    }
}

struct LabToolPill: View {
    let store: ChiefThinkingBurstLabStore
    let traceID: UUID
    let step: LabTraceStep
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isRunning = step.status == .running
        LabQuietButton(
            accessibilityLabel: "\(step.title), show arguments and output",
            action: { anchor in store.inspect(traceID, step: step.id, anchor: anchor) }
        ) { hovered in
            HStack(spacing: 4) {
                Image(systemName: step.kind.symbol)
                    .font(.system(size: 9, weight: .medium))
                Text(step.pillLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                // Always laid out: the pill keeps its width when the call finishes.
                Image(systemName: "checkmark")
                    .font(.system(size: 7, weight: .bold))
                    .opacity(isRunning ? 0 : 0.6)
            }
            .foregroundStyle(isRunning || hovered ? .primary : .secondary)
            .padding(.horizontal, 7)
            .frame(height: 21)
            .background(Capsule(style: .continuous).fill(LabPalette.subtleSurface(for: colorScheme)))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.primary.opacity(isRunning ? 0.3 : 0), lineWidth: 0.75)
            )
        }
        .fixedSize()
    }
}
