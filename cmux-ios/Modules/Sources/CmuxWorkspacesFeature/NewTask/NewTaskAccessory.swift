import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// What sits above the keyboard in the task composer: a banner when a start was refused or
/// can't happen, the attachments, and one row of controls (Task Options and attach, then the
/// agents and each setting as pills that scroll between the buttons, then Start).
struct NewTaskAccessory: View {
    let model: NewTaskModel
    let attaching: NewTaskAttaching
    let showOptions: () -> Void
    let start: () -> Void

    var body: some View {
        VStack(spacing: Spacing.snug) {
            if let refusal = model.refusal, !model.isSent {
                NewTaskBanner(title: "Couldn't start this task", message: refusal, symbol: "exclamationmark.circle.fill",
                              tint: Palette.dangerText)
                    .accessibilityIdentifier("taskComposer.refusal")
            } else if let blocker = model.blocker, ![.noPrompt, .noAgent].contains(blocker) {
                NewTaskBanner(title: nil, message: blocker.message, symbol: "exclamationmark.triangle.fill",
                              tint: Palette.warning)
                    .accessibilityIdentifier("taskComposer.blocker")
            }
            if NewTaskAttachmentStrip.shows(model, attaching) {
                NewTaskAttachmentStrip(model: model, attaching: attaching)
            }
            // One row, so the prompt keeps the height.
            HStack(spacing: Spacing.xs) {
                optionsButton
                NewTaskAttachMenu(model: model, attaching: attaching)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.s) {
                        NewTaskAgentsPill(model: model)
                        NewTaskSettingsPills(model: model)
                    }
                    .padding(.horizontal, Spacing.xs)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                // The pills fade at both ends where they slide under the buttons. A mask reads
                // only how opaque its colors are.
                .mask {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: Spacing.s)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: Spacing.s)
                    }
                }
                .accessibilityIdentifier("taskComposer.settingsRow")
                NewTaskStartButton(model: model, isReading: attaching.isReading, action: start)
            }
            .frame(height: Sizing.touch)
            .padding(.horizontal, Spacing.m)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .padding(.top, Spacing.s)
        .padding(.bottom, Spacing.tight)
        .background(Palette.bg)
    }

    /// Task Options: the workspace's name, Mac and folder. A sliders glyph: it sets the task up,
    /// it adds nothing.
    private var optionsButton: some View {
        Button(action: showOptions) {
            Image(systemName: "slider.horizontal.3")
                .font(NewTaskTypeface.optionsGlyph)
                .foregroundStyle(Palette.label)
                .frame(width: NewTaskSizing.control, height: NewTaskSizing.control)
                .glassEffect(.regular.interactive(), in: .circle)
                .frame(width: Sizing.touch, height: Sizing.touch)
                .contentShape(.rect)
        }
        .buttonStyle(.pressGlass)
        .disabled(model.isSent)
        .accessibilityLabel("Task Options")
        .accessibilityValue([model.mac?.name, model.folder.map(NewTaskWords.folderName)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("taskComposer.options")
    }
}

/// Start: the send arrow on the accent, with the number of agents when several run the task.
/// Where the task opens is the screen's subtitle (chosen in Task Options).
struct NewTaskStartButton: View {
    let model: NewTaskModel
    /// Photos or files are still being read: Start waits for them.
    let isReading: Bool
    let action: () -> Void

    var body: some View {
        let draft = model.shown
        let count = max(1, draft.picks.count)
        let blocker = model.blocker
        let enabled = blocker == nil && !isReading && !model.isSent
        Button(action: action) {
            Group {
                if model.isSent {
                    // The Mac is starting it: the arrow gives way to the spinner until it answers.
                    Spinner(size: NewTaskSizing.agentSpinner)
                } else {
                    Image(systemName: "arrow.up")
                        .font(NewTaskTypeface.startArrow)
                        .foregroundStyle(enabled ? Palette.onAccent : Palette.label3)
                }
            }
            .frame(width: NewTaskSizing.control, height: NewTaskSizing.control)
            .glassEffect(enabled ? .regular.tint(Palette.accent.color).interactive() : .regular, in: .circle)
            .overlay(alignment: .topTrailing) {
                if count > 1 {
                    Text("\(count)")
                        .font(NewTaskTypeface.pillChevron)
                        .monospacedDigit()
                        .foregroundStyle(enabled ? Palette.accent : Palette.label2)
                        .frame(minWidth: NewTaskSizing.startBadge, minHeight: NewTaskSizing.startBadge)
                        .background(Palette.bg, in: .circle)
                        .overlay(Circle().stroke(enabled ? Palette.accent : Palette.label3, lineWidth: NewTaskSizing.startBadgeStroke))
                        .offset(x: NewTaskSizing.startBadgeOffset, y: -NewTaskSizing.startBadgeOffset)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: Sizing.touch)
            .fixedSize()
            .contentShape(.rect)
        }
        .buttonStyle(.pressGlass)
        .disabled(!enabled)
        .accessibilityLabel(count > 1 ? "Start \(count)" : "Start")
        .accessibilityValue(model.isSent ? "Starting" : "in \(draft.launch.title)")
        .accessibilityHint(blocker?.message ?? (count > 1 ? "Starts the task on \(count) agents, one workspace each" : ""))
        .accessibilityIdentifier("taskComposer.start")
    }
}
