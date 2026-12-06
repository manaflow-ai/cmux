#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings > Developer > Stress (the `stress.mockAgents` switch): seeds N workspaces of Codex chats
/// (replayed over acpmux's protocol, `StressCodexMac`) over the mock data's Macs and sidebar
/// groups, sets how busy they are, and clears them.
struct StressMockSection: View {
    let store: AppStore
    @State private var fleet = StressMockFleet.shared
    @State private var count = StressMockPlan.defaultCount
    @State private var groups = 6
    @State private var rate: Double = StressMockFleet.shared.rate

    var body: some View {
        Section {
            Picker(selection: $count) {
                ForEach([50, 200, 500, 1000, 2000], id: \.self) { Text(verbatim: "\($0)").tag($0) }
            } label: {
                SettingsLabel(verbatim: "Workspaces", symbol: "square.stack.3d.up")
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.stress.count")
            Stepper(value: $groups, in: 1...8) {
                SettingsLabel(verbatim: "Groups: \(groups)", symbol: "folder")
            }
            .accessibilityIdentifier("settings.stress.groups")
            VStack(alignment: .leading) {
                SettingsLabel(verbatim: "Activity: \(rate.formatted(.number.precision(.fractionLength(0...1)))) changes/s", symbol: "waveform.path.ecg")
                Slider(value: $rate, in: 0...20, step: 0.5, onEditingChanged: { editing in if !editing { fleet.setRate(rate) } })
                    .accessibilityIdentifier("settings.stress.rate")
            }
            Button {
                fleet.setRate(rate)
                fleet.seed(count, groups: groups, into: store)
            } label: {
                SettingsLabel(verbatim: fleet.seeded > 0 ? "Seed Again" : "Seed", symbol: "plus.square.on.square")
            }
            .accessibilityIdentifier("settings.stress.seed")
            Button(role: .destructive) {
                fleet.clear()
            } label: {
                SettingsLabel(verbatim: "Clear", symbol: "trash")
            }
            .disabled(fleet.seeded == 0)
            // The label draws in the row's own color, so a disabled Clear dims as other disabled rows do.
            .opacity(fleet.seeded == 0 ? 0.4 : 1)
            .accessibilityIdentifier("settings.stress.clear")
        } header: {
            Text(verbatim: "Stress")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: fleet.seeded > 0
                     ? "\(fleet.seeded) stress workspaces of Codex chats, \(fleet.ticks) changes so far."
                     : "Recorded Codex turns replayed on this phone: no model, no network, no usage.")
                    .accessibilityIdentifier("settings.stress.status")
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "Paired with a DEV Mac? Run this there instead:")
                    Text(verbatim: "cmux dev stress-mock seed --tag TAG")
                        .font(theme.type.meta.monospaced())
                        .textSelection(.enabled)
                }
                .foregroundStyle(theme.colors.label3)
            }
        }
    }
}
#endif
