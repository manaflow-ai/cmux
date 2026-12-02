#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Read-only composer footer chip showing where a started chat runs (Mac `#71655`, `#72473`,
/// `#72483`): steady status dot for non-ready states (no green dot when ready), tapping opens a
/// compact card with Cloud specs, awake Load/Memory/Disk meters, and Wake machine when asleep.
/// Host-to-cloud and device moves remain Mac-only per `cmux-next-ios/SECURITY.md`.
struct ComposerMachineChip: View {
    let machine: AgentChatMachineState
    let isOffline: Bool
    let onOpenCard: () -> Void
    let onWakeMachine: () -> Void

    @State private var showsCard = false

    private var resolvedState: MachineChipState {
        machine.resolvedChipState(isOffline: isOffline)
    }

    var body: some View {
        let state = resolvedState
        let name = machine.displayName
        let stateWord = state.stateWord

        Button {
            showsCard = true
        } label: {
            ViewThatFits(in: .horizontal) {
                chipLabel(state: state, name: name, stateWord: stateWord, truncateName: false)
                if stateWord != nil {
                    chipLabel(state: state, name: name, stateWord: nil, truncateName: false)
                }
                chipLabel(state: state, name: name, stateWord: nil, truncateName: true)
                    .frame(minWidth: 72)
                compactChipLabel(state: state)
            }
            .padding(.horizontal, 6)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .accessibilityLabel(machine.accessibilityLabel(isOffline: isOffline))
        .accessibilityValue(stateWord ?? "")
        .accessibilityIdentifier("agentChat.composer.machine")
        .onChange(of: showsCard) { _, open in
            if open { onOpenCard() }
        }
        .popover(isPresented: $showsCard) {
            CloudMachineCardView(
                model: machine.cardModel(isOffline: isOffline),
                onWake: onWakeMachine
            )
            .presentationCompactAdaptation(.popover)
        }
    }

    private func chipLabel(
        state: MachineChipState,
        name: String,
        stateWord: String?,
        truncateName: Bool
    ) -> some View {
        HStack(spacing: 4) {
            leadMark(state: state)
            Group {
                if truncateName {
                    Text(name)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(name)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)

            if let stateWord {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize()
                Text(stateWord)
                    .font(.caption)
                    .foregroundStyle(stateTextColor(state.dot))
                    .lineLimit(1)
                    .fixedSize()
            }

            chevronMark
        }
    }

    private func compactChipLabel(state: MachineChipState) -> some View {
        HStack(spacing: 4) {
            leadMark(state: state)
            chevronMark
        }
    }

    private var chevronMark: some View {
        Image(systemName: "chevron.down")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tertiary)
            .fixedSize()
    }

    @ViewBuilder
    private func leadMark(state: MachineChipState) -> some View {
        Group {
            if state == .ready || state.dot == .none {
                Image(systemName: machine.kind.symbolName)
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
            } else {
                // Steady non-ready dot (yellow/grey/red) replacing the icon, no pulse animation.
                Circle()
                    .fill(dotColor(state.dot))
                    .frame(width: theme.metrics.macDot, height: theme.metrics.macDot)
            }
        }
        .frame(width: 14, height: 14)
    }

    private func dotColor(_ tone: MachineChipDotTone) -> Color {
        switch tone {
        case .none: .clear
        case .warning: .cmuxMobileWarning
        case .muted: Color(.systemGray)
        case .danger: .cmuxMobileDanger
        }
    }

    private func stateTextColor(_ tone: MachineChipDotTone) -> Color {
        switch tone {
        case .danger: .cmuxMobileDanger
        case .none, .warning, .muted: .secondary
        }
    }
}

/// Compact popover card opened from `ComposerMachineChip`.
struct CloudMachineCardView: View {
    let model: CloudMachineCardModel
    let onWake: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            switch model.usage {
            case .readings(let load, let memory, let disk):
                VStack(alignment: .leading, spacing: 8) {
                    if let load {
                        MachineCardMeterRow(
                            id: "load",
                            title: String(localized: "mobile.agentChat.machineCard.load", defaultValue: "Load", bundle: .module),
                            value: load.formattedValue,
                            fraction: load.fraction
                        )
                    }
                    if let memory {
                        MachineCardMeterRow(
                            id: "memory",
                            title: String(localized: "mobile.agentChat.machineCard.memory", defaultValue: "Memory", bundle: .module),
                            value: memory.formattedValue,
                            fraction: memory.fraction
                        )
                    }
                    if let disk {
                        MachineCardMeterRow(
                            id: "disk",
                            title: String(localized: "mobile.agentChat.machineCard.disk", defaultValue: "Disk", bundle: .module),
                            value: disk.formattedValue,
                            fraction: disk.fraction
                        )
                    }
                }
            case .unread:
                Text(String(localized: "mobile.agentChat.machineCard.usageUnread", defaultValue: "No usage reading from this machine yet", bundle: .module))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("agentChat.composer.machineCard.unread")
            case .asleep, .none:
                EmptyView()
            }

            if let note = model.note, !note.isEmpty {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(model.isNoteError ? Color.cmuxMobileDanger : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("agentChat.composer.machineCard.note")
            }

            if model.canWake {
                Button(action: onWake) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                            .imageScale(.small)
                        Text(String(localized: "mobile.agentChat.machineCard.wake", defaultValue: "Wake machine", bundle: .module))
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 40)
                    .background(Color.cmuxMobileFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
                .accessibilityIdentifier("agentChat.composer.machineCard.wake")
            }
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
        .accessibilityIdentifier("agentChat.composer.machineCard")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: model.kind.symbolName)
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                    Text(model.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .accessibilityIdentifier("agentChat.composer.machineCard.name")
                }
                if let specsText = model.specs?.formattedSpecs {
                    Text(specsText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("agentChat.composer.machineCard.specs")
                }
            }

            Spacer(minLength: 8)

            if let status = model.status {
                HStack(spacing: 5) {
                    if status == .waking {
                        CmuxSpinner()
                            .controlSize(.mini)
                    } else {
                        Circle()
                            .fill(statusDotColor(status))
                            .frame(width: theme.metrics.macDot, height: theme.metrics.macDot)
                    }
                    Text(status.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("agentChat.composer.machineCard.status")
            }
        }
    }

    private func statusDotColor(_ status: CloudMachineCardStatus) -> Color {
        switch status {
        case .awake: .cmuxMobileSuccess
        case .asleep: Color(.systemGray)
        case .waking, .reconnecting: .cmuxMobileWarning
        case .failed: .cmuxMobileDanger
        }
    }
}

private struct MachineCardMeterRow: View {
    let id: String
    let title: String
    let value: String
    let fraction: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(value)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            if let fraction {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.14))
                        Capsule()
                            .fill(meterTint(fraction))
                            .frame(width: max(0, proxy.size.width * min(1, max(0, fraction))))
                    }
                }
                .frame(height: 4)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityIdentifier("agentChat.composer.machineCard.meter.\(id)")
    }

    private func meterTint(_ fraction: Double) -> Color {
        fraction >= 0.85 ? .cmuxMobileWarning : .cmuxMobileAccent
    }
}
#endif
