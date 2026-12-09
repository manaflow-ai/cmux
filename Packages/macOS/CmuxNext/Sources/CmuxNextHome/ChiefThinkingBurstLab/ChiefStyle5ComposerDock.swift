import MessagesLabHome
import SwiftUI

// Style 5 · Composer-Anchored Live Dock.
//
// The transcript stays pure bubbles. Chief's live state floats in a glass dock just above the composer,
// where the person's eyes already are while they keep texting: what Chief took in ("Reading your 3
// messages") and what it runs now ("Checking PR #78112"), with the time. A new burst message shows up in
// the dock the moment Chief takes it. The dock leaves when the reply lands; each reply keeps a quiet
// "Inspect 4 calls" link that opens the glass trace panel.

/// Room the transcript keeps under its last row so the dock never covers it. Always kept, so the dock
/// coming and going never moves the transcript.
let composerDockClearance: CGFloat = 52

/// The dock, pinned to the bottom of the pane.
struct ComposerDockView: View {
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if store.isLive {
                Button(action: { inspect() }) {
                    HStack(spacing: compact ? 7 : 8) {
                        LabBreathingDot(size: 7)
                        if let intake = intakeText {
                            Text(intake)
                                .font(.system(size: compact ? 11 : 12, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize()
                                .contentTransition(reduceMotion ? .identity : .numericText())
                            Text("·").foregroundStyle(.tertiary)
                        }
                        Text(store.liveHeadline)
                            .font(.system(size: compact ? 11 : 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .id(store.liveHeadline)
                            .transition(reduceMotion ? .identity : .push(from: .bottom))
                        Text(store.liveElapsedText)
                            .font(.system(size: compact ? 10.5 : 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                    .padding(.horizontal, compact ? 12 : 14)
                    .padding(.vertical, compact ? 7 : 8)
                    .clipped()
                    .chiefLiquidGlass(cornerRadius: compact ? 15 : 17, interactive: true)
                    .contentShape(Capsule())
                }
                .buttonStyle(ChiefTactileButtonStyle())
                .focusEffectDisabled()
                .help("Show every thought and tool call")
                .accessibilityLabel(accessibilityText)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .offset(y: 10).combined(with: .opacity),
                            removal: .offset(y: 6).combined(with: .opacity)
                        )
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(LabMotion.animation(LabMotion.settle, reduceMotion: reduceMotion), value: store.isLive)
        .animation(LabMotion.animation(LabMotion.morph, reduceMotion: reduceMotion), value: store.liveHeadline)
        .animation(LabMotion.animation(LabMotion.settle, reduceMotion: reduceMotion), value: intakeText)
    }

    /// What Chief took in: "Holding 3", "Reading your 3 messages", "Read your note".
    private var intakeText: String? {
        if store.isCoalescing {
            let held = store.heldMessageCount
            return held > 1 ? "Holding \(held)" : "Holding"
        }
        guard let trace = store.activeTrace else { return nil }
        if trace.activeStep?.kind == .steer {
            return "Read your note"
        }
        return trace.messageCount > 1 ? "Reading your \(trace.messageCount) messages" : nil
    }

    private var accessibilityText: String {
        let intake = intakeText.map { $0 + ", " } ?? ""
        return "Chief: " + intake + store.liveHeadline + ". Show trace"
    }

    private func inspect() {
        guard let trace = store.activeTrace else { return }
        store.inspectTrace(trace.id)
    }
}

/// "Inspect 4 calls" under a finished reply.
struct ComposerDockInspectLink: View {
    let trace: LabTurnTrace
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false

    var body: some View {
        let calls = trace.toolSteps.count
        LabQuietButton(action: { store.inspectTrace(trace.id) }) { hovered in
            HStack(spacing: 3) {
                Text("Inspect \(calls) \(calls == 1 ? "call" : "calls")")
                    .font(.system(size: compact ? 10.5 : 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(hovered ? .primary : .secondary)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.leading, 4)
            .padding(.vertical, 1)
        }
        .accessibilityLabel("Inspect \(calls) tool calls")
    }
}
