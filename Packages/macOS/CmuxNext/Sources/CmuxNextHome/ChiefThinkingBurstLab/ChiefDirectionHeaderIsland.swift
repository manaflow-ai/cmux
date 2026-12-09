import SwiftUI

/// The `CH Chief` capsule over every pane's transcript. In direction 1 it is the whole activity
/// display: while Chief works it widens into a live status lens (`Reading PR #78112 · 3/4 · 3.1s`)
/// and narrows back when the reply lands. The transcript between the bubbles stays empty.
struct LabChiefHeader: View {
    let store: ChiefThinkingBurstLabStore
    let direction: LabDirection
    @State private var anchor = LabAnchorBox()
    @Environment(\.colorScheme) private var colorScheme

    private var isIsland: Bool { direction == .headerIsland }
    private var liveTrace: LabTurnTrace? { isIsland ? store.activeTrace : nil }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 10)
            if isIsland {
                Button {
                    guard let traceID = store.latestTraceID else { return }
                    store.inspect(traceID, anchor: anchor.screenRect)
                } label: {
                    capsule
                }
                .buttonStyle(LabPressStyle())
                .focusEffectDisabled()
                .accessibilityLabel(liveTrace == nil ? "Chief, show the last turn's trace" : "Chief is working, show the turn's trace")
            } else {
                capsule
                    .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 10)
        }
    }

    private var capsule: some View {
        HStack(spacing: 6) {
            avatar
            if let trace = liveTrace {
                LabIslandStatus(store: store, trace: trace)
                    .transition(.opacity)
            } else {
                Text("Chief")
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize()
                    .transition(.opacity)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 11)
        .frame(height: 28)
        .clipShape(Capsule(style: .continuous))
        .contentShape(Capsule(style: .continuous))
        .labGlass(interactive: isIsland)
        .background(LabAnchorProbe(box: anchor).allowsHitTesting(false))
    }

    /// The avatar carries the turn's progress as a ring: tool calls done out of the calls planned.
    private var avatar: some View {
        ZStack {
            Circle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.08))
            Text("CH")
                .font(.system(size: 8.5, weight: .semibold))
            if let trace = liveTrace {
                Circle()
                    .trim(from: 0, to: max(0.05, CGFloat(trace.completedToolCount) / CGFloat(max(1, trace.plannedTools))))
                    .stroke(Color.primary.opacity(0.62), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(0.75)
                    .transition(.opacity)
            }
        }
        .frame(width: 20, height: 20)
    }
}

/// The island's live line. The step title rolls as Chief moves on; a fold or replan takes the
/// line for a moment, so a follow-up's arrival is seen where the eye already is.
private struct LabIslandStatus: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace

    var body: some View {
        let title = store.foldFlash?.line ?? trace.runningStep?.title ?? "Thinking"
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
                .id(title)
                .transition(.labRoll)
            if !trace.isListening {
                Text("·").foregroundStyle(.tertiary)
                Text("\(trace.toolPosition)/\(trace.plannedTools)")
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .fixedSize()
            }
            Text("·").foregroundStyle(.tertiary)
            LabElapsedText(store: store, since: trace.startedAt)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize()
                .frame(minWidth: 26, alignment: .trailing)
        }
        .font(.system(size: 10.5))
    }
}

/// Direction 1's preserved receipt: a quiet chip on the reply's lower edge, like a tapback.
struct LabIslandCallsChip: View {
    let store: ChiefThinkingBurstLabStore
    let trace: LabTurnTrace
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let calls = LabFormat.calls(trace.toolSteps.count)
        LabQuietButton(
            accessibilityLabel: "\(calls), show the turn's trace",
            action: { anchor in store.inspect(trace.id, anchor: anchor) }
        ) { hovered in
            Text(calls)
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(hovered ? .primary : .secondary)
                .padding(.horizontal, 7)
                .frame(height: 18)
                .background(Capsule(style: .continuous).fill(LabPalette.chip(for: colorScheme)))
                .overlay(Capsule(style: .continuous).strokeBorder(LabPalette.hairline(for: colorScheme), lineWidth: 0.5))
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0 : 0.06), radius: 1, y: 0.5)
        }
    }
}
