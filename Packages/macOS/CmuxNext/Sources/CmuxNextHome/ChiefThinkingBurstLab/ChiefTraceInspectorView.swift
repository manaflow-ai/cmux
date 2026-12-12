import SwiftUI

/// What the floating inspector panel shows: Chief's thoughts, then every call and event of the
/// turn with its arguments and output. The dropdown opens the step that was clicked; the drawer
/// opens every step.
struct LabTraceInspectorView: View {
    let store: ChiefThinkingBurstLabStore
    let onClose: () -> Void
    /// Steps the person opened or closed by hand, against the presentation's default.
    @State private var toggled: Set<UUID> = []
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle()
                .fill(LabPalette.hairline(for: colorScheme))
                .frame(height: 0.5)
            if let trace = store.inspectedTrace {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            thoughts(trace)
                            steps(trace)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: store.focusedStepID) { _, stepID in
                        if let stepID { proxy.scrollTo(stepID, anchor: .center) }
                    }
                    .onAppear {
                        if let stepID = store.focusedStepID { proxy.scrollTo(stepID, anchor: .center) }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No turn yet")
                        .font(.system(size: 13, weight: .medium))
                    Text("Send Chief a message. Its thinking and tool calls show here.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                Spacer(minLength: 0)
            }
        }
        // Each open starts from its own default: what was opened by hand last time does not carry over.
        .onChange(of: store.inspectVersion) { _, _ in
            toggled.removeAll()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Turn trace")
                    .font(.system(size: 13, weight: .semibold))
                if let trace = store.inspectedTrace {
                    HStack(spacing: 4) {
                        Text(LabFormat.calls(trace.toolSteps.count))
                        Text("·").foregroundStyle(.tertiary)
                        LabElapsedText(store: store, since: trace.startedAt, until: trace.completedAt)
                        if !trace.isCompleted {
                            Text("·").foregroundStyle(.tertiary)
                            Text("working")
                        }
                    }
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(LabPressStyle())
            .focusEffectDisabled()
            .accessibilityLabel("Close turn trace")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 9)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func thoughts(_ trace: LabTurnTrace) -> some View {
        let all = store.inspectorIsDrawer ? Self.thoughtLines(trace) : [trace.thought]
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel(trace.isCompleted ? "Thinking" : "Thinking now")
            // Each sentence is in the list once, so the sentence is the row's identity.
            ForEach(all, id: \.self) { line in
                Text(line)
                    .font(.system(size: 12))
                    .lineSpacing(2)
                    .foregroundStyle(line == all.last ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    /// Every sentence Chief thought this turn, oldest first, each once.
    private static func thoughtLines(_ trace: LabTurnTrace) -> [String] {
        var lines: [String] = []
        for thought in trace.steps.compactMap(\.thought) + [trace.thought] where !lines.contains(thought) {
            lines.append(thought)
        }
        return lines
    }

    private func steps(_ trace: LabTurnTrace) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("Calls and events")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(trace.steps) { step in
                    stepRow(step, isLast: step.id == trace.steps.last?.id)
                        .id(step.id)
                }
            }
        }
    }

    private func isOpen(_ step: LabTraceStep) -> Bool {
        let opensByDefault = store.inspectorIsDrawer || store.focusedStepID == step.id
        return opensByDefault != toggled.contains(step.id)
    }

    private func toggle(_ id: UUID) {
        if toggled.contains(id) {
            toggled.remove(id)
        } else {
            toggled.insert(id)
        }
    }

    private func stepRow(_ step: LabTraceStep, isLast: Bool) -> some View {
        let open = isOpen(step)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if reduceMotion {
                    toggle(step.id)
                } else {
                    withAnimation(LabMotion.snap) { toggle(step.id) }
                }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: step.kind.symbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(step.status == .running ? .primary : .secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(step.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(step.toolName)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    LabStepDuration(store: store, step: step)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel("\(step.title), \(open ? "hide" : "show") arguments and output")

            if open {
                VStack(alignment: .leading, spacing: 8) {
                    detail("Arguments", step.input)
                    detail("Output", step.output)
                }
                .padding(.leading, 24)
                .padding(.bottom, 10)
                .transition(.opacity)
            }

            if !isLast {
                Rectangle()
                    .fill(LabPalette.hairline(for: colorScheme))
                    .frame(height: 0.5)
                    .padding(.leading, 24)
            }
        }
    }

    private func detail(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .lineSpacing(1.5)
                .foregroundStyle(Color.primary.opacity(0.88))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LabPalette.subtleSurface(for: colorScheme))
                )
        }
    }
}
