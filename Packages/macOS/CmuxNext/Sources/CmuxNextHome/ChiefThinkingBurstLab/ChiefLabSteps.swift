import MessagesLabHome
import SwiftUI

// MARK: - Step status glyph

/// A step's state in a list: breathing while it runs, a small check once done, an arrow for a folded note.
struct LabStepGlyph: View {
    let step: LabTraceStep

    var body: some View {
        Group {
            if step.status == .running {
                LabBreathingDot(size: 6)
            } else if step.kind == .steer {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: 12, height: 12)
    }
}

/// One step as a row inside a trace card (orb card, shelf list): glyph, title, time. A click opens the
/// glass trace panel on that step.
struct LabStepRow: View {
    let step: LabTraceStep
    var compact: Bool = false
    let onInspect: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onInspect) {
            HStack(spacing: 7) {
                LabStepGlyph(step: step)
                Text(step.title)
                    .font(.system(size: compact ? 11.5 : 12))
                    .foregroundStyle(step.status == .running || isHovered ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                Text(step.durationText)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .help("\(step.toolName) · \(step.target)")
    }
}

// MARK: - Live state the styles read

extension ChiefThinkingBurstLabStore {
    /// The live headline every style words its own way: what Chief does now.
    var liveHeadline: String {
        if isCoalescing {
            return "Waiting for more"
        }
        guard let trace = activeTrace else { return "" }
        guard let step = trace.activeStep else { return "Thinking" }
        return step.status == .running ? step.title : "Thinking"
    }

    /// Time since the turn (or the hold) began, "2.4s".
    var liveElapsedText: String {
        if isCoalescing {
            return String(format: "%.1fs", Double(max(0, coalesceRemainingMs)) / 1000)
        }
        return activeTrace?.formattedDuration(at: now) ?? ""
    }

    var isLive: Bool { isCoalescing || activeTrace != nil }
}
