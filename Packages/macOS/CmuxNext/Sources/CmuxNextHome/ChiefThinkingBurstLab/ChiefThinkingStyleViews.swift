import MessagesLabHome
import SwiftUI

// MARK: - Shared Pressable Button Style (Emil: scale 0.97, 140ms easeOut, no weight shift)

struct ChiefTactileButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

// MARK: - Top Chief Header (becomes the Dynamic Liquid Glass Lens in Style 3)

struct ChiefLabHeaderView: View {
    let store: ChiefThinkingBurstLabStore
    let style: HomeThinkingPresentationStyle
    var compact: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var showsExpandedLens: Bool {
        style == .headerDynamicLens && (store.activeTrace != nil || store.isCoalescing)
    }

    var body: some View {
        HStack {
            Spacer(minLength: 4)
            Button {
                if let active = store.activeTrace {
                    store.inspectTrace(active.id)
                } else if let latest = store.messages.last(where: { $0.completedTrace != nil })?.completedTrace {
                    store.inspectTrace(latest.id)
                }
            } label: {
                HStack(spacing: compact ? 6 : 8) {
                    ZStack {
                        Circle()
                            .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.09))
                            .frame(width: compact ? 20 : 24, height: compact ? 20 : 24)
                        Text("CH")
                            .font(.system(size: compact ? 8.5 : 10, weight: .semibold))
                            .foregroundStyle(.primary)
                    }

                    if showsExpandedLens {
                        if store.isCoalescing {
                            HStack(spacing: 4) {
                                Text("Chief")
                                    .font(.system(size: compact ? 11.5 : 13, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text("·")
                                    .foregroundStyle(.tertiary)
                                Text(store.coalesceStatusText)
                                    .font(.system(size: compact ? 11 : 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text("\(store.coalesceRemainingMs)ms")
                                    .font(.system(size: compact ? 10 : 11).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        } else if let trace = store.activeTrace {
                            HStack(spacing: compact ? 4 : 6) {
                                if !compact {
                                    Text("Chief")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Text("·")
                                        .foregroundStyle(.tertiary)
                                }
                                Text(trace.activeStep?.title ?? "Thinking…")
                                    .font(.system(size: compact ? 11 : 12, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text("(\(trace.activeStepNumber())/\(max(trace.plannedStepCount, trace.activeStepNumber())))")
                                    .font(.system(size: compact ? 10 : 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(trace.formattedDuration(at: store.now))
                                    .font(.system(size: compact ? 10 : 11).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        HStack(spacing: 4) {
                            Text("Chief")
                                .font(.system(size: compact ? 12 : 13, weight: .semibold))
                                .foregroundStyle(.primary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: compact ? 9 : 10, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.horizontal, showsExpandedLens ? (compact ? 10 : 14) : (compact ? 10 : 12))
                .padding(.vertical, compact ? 5 : 6)
                .chiefLiquidGlass(cornerRadius: compact ? 15 : 18, interactive: true)
                .opacity(isHovered ? 0.94 : 1.0)
            }
            .buttonStyle(ChiefTactileButtonStyle())
            .focusEffectDisabled()
            .onHover { isHovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showsExpandedLens)
            .accessibilityLabel("Chief header status")
            Spacer(minLength: 4)
        }
        .padding(.vertical, compact ? 7 : 10)
    }
}

// MARK: - Live Activity Slot (rendered at bottom of stream while Chief is working or coalescing)

struct ChiefLiveThinkingArea: View {
    let store: ChiefThinkingBurstLabStore
    let style: HomeThinkingPresentationStyle
    var compact: Bool = false

    var body: some View {
        if store.isCoalescing, style != .headerDynamicLens {
            ChiefCoalescingStatusRow(store: store, compact: compact)
        } else if let trace = store.activeTrace {
            switch style {
            case .whisperGlassPill:
                WhisperGlassPillLiveView(trace: trace, now: store.now, compact: compact) {
                    store.inspectTrace(trace.id)
                }
            case .inlineCollapsibleTrail:
                InlineCollapsibleTrailLiveView(trace: trace, now: store.now, compact: compact)
            case .headerDynamicLens:
                // Style 3 keeps the chat stream 100% pure iMessage bubbles; live state is in ChiefLabHeaderView.
                EmptyView()
            case .liveThoughtChips:
                LiveThoughtBubbleChipsView(trace: trace, now: store.now, compact: compact) { stepID in
                    store.inspectTrace(trace.id, focusStep: stepID)
                }
            case .instantAckCompactBar:
                InstantAckCompactBarLiveView(trace: trace, now: store.now, compact: compact) {
                    store.inspectTrace(trace.id)
                }
            }
        }
    }
}

// MARK: - Completed Turn Receipt Slot (attached to every completed Chief reply — never disappears!)

struct ChiefCompletedReceiptView: View {
    let trace: LabTurnTrace
    let style: HomeThinkingPresentationStyle
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false

    var body: some View {
        switch style {
        case .whisperGlassPill:
            WhisperGlassPillCompletedReceipt(trace: trace) {
                store.inspectTrace(trace.id)
            }
        case .inlineCollapsibleTrail:
            InlineCollapsibleTrailCompletedView(
                trace: trace,
                isExpanded: store.expandedInlineTraceIDs.contains(trace.id),
                compact: compact,
                onToggle: { store.toggleInlineTrace(trace.id) }
            )
        case .headerDynamicLens:
            HeaderDynamicLensMicroCaption(trace: trace) {
                store.inspectTrace(trace.id)
            }
        case .liveThoughtChips:
            LiveThoughtCompletedChipBar(trace: trace) { stepID in
                store.inspectTrace(trace.id, focusStep: stepID)
            }
        case .instantAckCompactBar:
            InstantAckCompactBarCompletedView(trace: trace) {
                store.inspectTrace(trace.id)
            }
        }
    }
}

// MARK: - Coalescing Status Row (Typing-Aware 800ms Burst Window)

private struct ChiefCoalescingStatusRow: View {
    let store: ChiefThinkingBurstLabStore
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "ellipsis.bubble")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(store.coalesceStatusText)
                .font(.system(size: compact ? 11 : 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Text("\(store.coalesceRemainingMs)ms")
                .font(.system(size: compact ? 10 : 11).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, compact ? 10 : 12)
        .padding(.vertical, compact ? 5 : 6)
        .chiefLiquidGlass(cornerRadius: 14, interactive: false)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Style 1: Whisper Glass Pill

private struct WhisperGlassPillLiveView: View {
    let trace: LabTurnTrace
    let now: Date
    var compact: Bool = false
    let onInspect: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let activeLabel = trace.activeStep?.title ?? "Thinking…"
        let tools = trace.toolSteps.count
        Button(action: onInspect) {
            HStack(spacing: compact ? 5 : 7) {
                Image(systemName: trace.activeStep?.kind.sfSymbol ?? "text.alignleft")
                    .font(.system(size: compact ? 10 : 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: compact ? 12 : 14)
                Text(activeLabel)
                    .font(.system(size: compact ? 11 : 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(reduceMotion ? .identity : .opacity)
                if tools > 0 {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("\(tools) \(tools == 1 ? "tool" : "tools")")
                        .font(.system(size: compact ? 10.5 : 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(trace.formattedDuration(at: now))
                    .font(.system(size: compact ? 10.5 : 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 6 : 7)
            .chiefLiquidGlass(cornerRadius: 15, interactive: true)
            .opacity(isHovered ? 0.92 : 1.0)
        }
        .buttonStyle(ChiefTactileButtonStyle())
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: activeLabel)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WhisperGlassPillCompletedReceipt: View {
    let trace: LabTurnTrace
    let onInspect: () -> Void
    @State private var isHovered = false

    var body: some View {
        let tools = trace.toolSteps.count
        let duration = trace.formattedDuration(at: trace.completedAt ?? Date())
        Button(action: onInspect) {
            HStack(spacing: 5) {
                Text("Worked \(duration)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                Text("·")
                    .foregroundStyle(.tertiary)
                Text("\(tools) \(tools == 1 ? "tool" : "tools")")
                    .font(.system(size: 11).monospacedDigit())
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(isHovered ? .primary : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(ChiefTactileButtonStyle())
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Style 2: Inline Collapsible Trail

private struct InlineCollapsibleTrailLiveView: View {
    let trace: LabTurnTrace
    let now: Date
    var compact: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .top, spacing: compact ? 8 : 10) {
            Rectangle()
                .fill(LabPalette.hairlineBorder(for: colorScheme))
                .frame(width: 1)
                .padding(.vertical, 3)

            VStack(alignment: .leading, spacing: 5) {
                ForEach(trace.steps) { step in
                    HStack(spacing: 6) {
                        Image(systemName: step.status == .completed ? "checkmark" : step.kind.sfSymbol)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(step.status == .running ? .primary : .tertiary)
                            .frame(width: 11)
                        Text(step.status == .running ? "\(step.title)…" : step.title)
                            .font(.system(size: compact ? 11.5 : 12, weight: .regular))
                            .foregroundStyle(step.status == .running ? .primary : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(String(format: "%.1fs", step.duration))
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                }
            }
        }
        .padding(.leading, compact ? 4 : 8)
        .padding(.vertical, 4)
        .frame(maxWidth: compact ? .infinity : 460, alignment: .leading)
    }
}

private struct InlineCollapsibleTrailCompletedView: View {
    let trace: LabTurnTrace
    let isExpanded: Bool
    var compact: Bool = false
    let onToggle: () -> Void
    @State private var expandedStepIDs: Set<UUID> = []
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let duration = trace.formattedDuration(at: trace.completedAt ?? Date())
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if reduceMotion {
                    onToggle()
                } else {
                    withAnimation(.easeOut(duration: 0.16)) { onToggle() }
                }
            } label: {
                HStack(spacing: 5) {
                    Text("\(trace.steps.count) steps")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(duration)
                        .font(.system(size: 11).monospacedDigit())
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                }
                .foregroundStyle(isHovered ? .primary : .secondary)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { isHovered = $0 }

            if isExpanded {
                HStack(alignment: .top, spacing: compact ? 8 : 10) {
                    Rectangle()
                        .fill(LabPalette.hairlineBorder(for: colorScheme))
                        .frame(width: 1)
                        .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(trace.steps) { step in
                            let detailOpen = expandedStepIDs.contains(step.id)
                            VStack(alignment: .leading, spacing: 4) {
                                Button {
                                    if expandedStepIDs.contains(step.id) {
                                        expandedStepIDs.remove(step.id)
                                    } else {
                                        expandedStepIDs.insert(step.id)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: step.kind.sfSymbol)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.tertiary)
                                            .frame(width: 11)
                                        Text(step.title)
                                            .font(.system(size: compact ? 11.5 : 12))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 4)
                                        Text(String(format: "%.1fs", max(0.1, step.duration)))
                                            .font(.system(size: 10.5).monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                            .fixedSize()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .focusEffectDisabled()

                                if detailOpen {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(step.inputPreview)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        Text(step.outputPreview)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.primary.opacity(0.85))
                                    }
                                    .padding(.leading, 16)
                                    .padding(.vertical, 3)
                                }
                            }
                        }
                    }
                }
                .padding(.leading, compact ? 4 : 6)
                .frame(maxWidth: compact ? .infinity : 460, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Style 3: Header Dynamic Lens Micro-Caption on Completed Bubbles

private struct HeaderDynamicLensMicroCaption: View {
    let trace: LabTurnTrace
    let onInspect: () -> Void
    @State private var isHovered = false

    var body: some View {
        let tools = trace.toolSteps.count
        let duration = trace.formattedDuration(at: trace.completedAt ?? Date())
        Button(action: onInspect) {
            HStack(spacing: 4) {
                Text("\(tools) \(tools == 1 ? "tool" : "tools")")
                    .font(.system(size: 10.5).monospacedDigit())
                Text("·")
                Text(duration)
                    .font(.system(size: 10.5).monospacedDigit())
            }
            .foregroundStyle(isHovered ? .primary : .tertiary)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Style 4: Live Thought Bubble + Tool Chips

private struct LiveThoughtBubbleChipsView: View {
    let trace: LabTurnTrace
    let now: Date
    var compact: Bool = false
    let onInspectStep: (UUID?) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // iMessage-native incoming thought bubble replacing static "..." dots.
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text("Thinking")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(trace.formattedDuration(at: now))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Text(trace.currentThought)
                    .font(.system(size: compact ? 12 : 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, compact ? 11 : 13)
            .padding(.vertical, compact ? 7.5 : 9)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LabPalette.incomingBubbleFill(for: colorScheme))
            )
            .frame(maxWidth: compact ? .infinity : 440, alignment: .leading)

            if !trace.toolSteps.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(trace.toolSteps) { step in
                            ToolCategoryChipButton(step: step, compact: compact) {
                                onInspectStep(step.id)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LiveThoughtCompletedChipBar: View {
    let trace: LabTurnTrace
    let onInspectStep: (UUID?) -> Void

    var body: some View {
        let duration = trace.formattedDuration(at: trace.completedAt ?? Date())
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(trace.toolSteps) { step in
                    ToolCategoryChipButton(step: step, compact: true) {
                        onInspectStep(step.id)
                    }
                }
                Text(duration)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ToolCategoryChipButton: View {
    let step: LabTraceStep
    var compact: Bool = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: step.kind.sfSymbol)
                    .font(.system(size: compact ? 9 : 10.5, weight: .medium))
                    .foregroundStyle(step.status == .running ? .primary : .secondary)
                Text(step.kind.chipLabel)
                    .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                    .foregroundStyle(step.status == .running ? .primary : .secondary)
                if step.status == .completed {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, compact ? 7 : 10)
            .padding(.vertical, compact ? 3.5 : 5)
            .chiefLiquidGlass(cornerRadius: 11, interactive: true)
            .opacity(isHovered ? 0.88 : 1.0)
        }
        .buttonStyle(ChiefTactileButtonStyle())
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
        .help("\(step.title) (\(step.toolName))")
    }
}

// MARK: - Style 5: Instant-Ack Compact Bar + Floating Trace

private struct InstantAckCompactBarLiveView: View {
    let trace: LabTurnTrace
    let now: Date
    var compact: Bool = false
    let onInspect: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: compact ? 6 : 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(trace.ackLine)
                    .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("Step \(trace.activeStepNumber()) of \(max(trace.plannedStepCount, trace.activeStepNumber())) · \(trace.formattedDuration(at: now))")
                    .font(.system(size: compact ? 10.5 : 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button(action: onInspect) {
                HStack(spacing: 4) {
                    if !compact {
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    Text("Inspect")
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, compact ? 8 : 10)
                .padding(.vertical, compact ? 4 : 5)
                .chiefLiquidGlass(cornerRadius: 11, interactive: true)
                .opacity(isHovered ? 0.88 : 1.0)
            }
            .buttonStyle(ChiefTactileButtonStyle())
            .focusEffectDisabled()
            .onHover { isHovered = $0 }
        }
        .padding(.horizontal, compact ? 10 : 12)
        .padding(.vertical, compact ? 7 : 8)
        .chiefLiquidGlass(cornerRadius: 13, interactive: false)
        .frame(maxWidth: compact ? .infinity : 460, alignment: .leading)
    }
}

private struct InstantAckCompactBarCompletedView: View {
    let trace: LabTurnTrace
    let onInspect: () -> Void
    @State private var isHovered = false

    var body: some View {
        let count = trace.steps.count
        let duration = trace.formattedDuration(at: trace.completedAt ?? Date())
        HStack(spacing: 7) {
            Text("\(count) of \(count) steps · \(duration)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
            Button(action: onInspect) {
                Text("Inspect")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isHovered ? .primary : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .chiefLiquidGlass(cornerRadius: 9, interactive: true)
            }
            .buttonStyle(ChiefTactileButtonStyle())
            .focusEffectDisabled()
            .onHover { isHovered = $0 }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
