import MessagesLabHome
import SwiftUI

// Style 2 · Morphing Liquid Glass Orb + Step Ribbon.
//
// A small glass capsule sits on Chief's side of the transcript, where the reply will land. It holds a
// breathing orb, a one-line ticker that rolls up to each new step, a ribbon of step ticks and the time.
// The capsule's width follows the ticker on a critically damped spring, so it never jitters. A click
// grows the same glass into a vertical trace card; once the reply lands, the capsule shrinks to a
// "5 steps · 5.4s" receipt above the bubble that opens into the same card.

/// The live orb (holding or working). `namespace` lets the capsule morph into the receipt at hand-off.
struct GlassOrbLive: View {
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false
    let namespace: Namespace.ID

    var body: some View {
        let trace = store.activeTrace
        GlassOrbSurface(
            store: store,
            trace: trace,
            headline: store.liveHeadline,
            elapsed: store.liveElapsedText,
            live: true,
            heldCount: store.isCoalescing ? store.heldMessageCount : 0,
            compact: compact
        )
        .matchedGeometryEffect(id: trace.map { "orb-\($0.id)" } ?? "orb-hold", in: namespace)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The settled orb above a finished reply.
struct GlassOrbReceipt: View {
    let trace: LabTurnTrace
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false
    let namespace: Namespace.ID

    var body: some View {
        let steps = trace.steps.count
        GlassOrbSurface(
            store: store,
            trace: trace,
            headline: "\(steps) \(steps == 1 ? "step" : "steps")",
            elapsed: trace.formattedDuration(at: trace.completedAt ?? store.now),
            live: false,
            heldCount: 0,
            compact: compact
        )
        .matchedGeometryEffect(id: "orb-\(trace.id)", in: namespace)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One glass surface that is either the capsule or, expanded, the trace card.
private struct GlassOrbSurface: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace?
    let headline: String
    let elapsed: String
    let live: Bool
    let heldCount: Int
    var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var expanded: Bool {
        guard let trace else { return false }
        return store.isExpanded(.glassOrb, trace.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: { toggle() }) {
                capsuleRow
                    .contentShape(Rectangle())
            }
            .buttonStyle(ChiefTactileButtonStyle())
            .focusEffectDisabled()
            .accessibilityLabel(live ? "Chief: \(headline). \(expanded ? "Hide" : "Show") steps" : "\(headline). \(expanded ? "Hide" : "Show") steps")

            if expanded, let trace {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 0.5)
                    .padding(.horizontal, 10)
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(trace.steps) { step in
                        LabStepRow(step: step, compact: compact) {
                            store.inspectTrace(trace.id, focusStep: step.id)
                        }
                    }
                    if !live, trace.messageCount > 1 {
                        Text("Answered \(trace.messageCount) messages in one turn")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 3)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .frame(maxWidth: cardMaxWidth, alignment: .leading)
        .chiefLiquidGlass(cornerRadius: expanded ? 14 : (compact ? 13 : 14), interactive: true)
        .animation(LabMotion.animation(LabMotion.morph, reduceMotion: reduceMotion), value: headline)
        .animation(LabMotion.animation(LabMotion.morph, reduceMotion: reduceMotion), value: expanded)
    }

    /// The capsule hugs its content; the open card takes the column (420pt at most in Single).
    private var cardMaxWidth: CGFloat? {
        guard expanded else { return nil }
        return compact ? CGFloat.infinity : 420
    }

    private var capsuleRow: some View {
        HStack(spacing: compact ? 6 : 7) {
            LabBreathingDot(size: compact ? 7 : 8, active: live)
            ticker
            if let trace, trace.plannedStepCount > 0 || !trace.steps.isEmpty {
                StepRibbon(trace: trace, live: live)
            }
            Text(elapsed)
                .font(.system(size: compact ? 10.5 : 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
            if trace != nil {
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
        }
        .padding(.leading, compact ? 9 : 10)
        .padding(.trailing, compact ? 10 : 11)
        .padding(.vertical, compact ? 6 : 7)
    }

    /// The step name rolls up when it changes; the capsule's width follows on the spring. The text hugs
    /// its own width and truncates only when the column is narrower than the capsule.
    private var ticker: some View {
        ZStack(alignment: .leading) {
            Text(heldCount > 1 ? "\(headline) · \(heldCount) held" : headline)
                .font(.system(size: compact ? 11 : 12, weight: .medium))
                .foregroundStyle(live ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .id(headline)
                .transition(
                    reduceMotion
                        ? .identity
                        : .asymmetric(
                            insertion: .offset(y: 9).combined(with: .opacity),
                            removal: .offset(y: -9).combined(with: .opacity)
                        )
                )
        }
        .clipped()
    }

    private func toggle() {
        guard let trace else { return }
        store.toggleExpanded(.glassOrb, trace.id)
    }
}

/// One tick per planned step: done ones solid, the running one breathing, the rest faint.
private struct StepRibbon: View {
    let trace: LabTurnTrace
    let live: Bool

    var body: some View {
        let done = trace.steps.filter { $0.status == .completed }.count
        let running = trace.steps.contains { $0.status == .running }
        let total = max(trace.steps.count, trace.plannedStepCount + (trace.steps.contains { !$0.kind.isToolCall } ? 1 : 0))
        HStack(spacing: 2.5) {
            ForEach(0..<min(total, 9), id: \.self) { index in
                Group {
                    if live, running, index == done {
                        LabBreathingDot(size: 4)
                    } else {
                        Circle()
                            .fill(Color.primary.opacity(index < done ? 0.55 : 0.14))
                            .frame(width: 4, height: 4)
                    }
                }
            }
        }
        .accessibilityLabel("\(done) of \(total) steps done")
    }
}
