#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The mode picker, its explanation and, in Priority Order, the reorderable
/// device list (visible ranks and drag handles, always in reorder mode, as
/// in the classic app's size sheet, PR #18866).
struct HostSizePolicyEditor: View {
    let model: HostSizePolicyModel
    /// Who is on the terminal now (the Connected Devices sheet), for names.
    var presentation: TerminalSizingPresentation?

    var body: some View {
        switch model.load {
        case .loading:
            Section {
                CmuxMobileGutterRow {
                    CmuxSpinner()
                } content: {
                    Text("Asking the Mac…", bundle: .module).foregroundStyle(theme.colors.label2)
                }
            }
        case .failed(let message):
            Section {
                // The settings pages' failed-load row: the reason, and Try Again beside it.
                CmuxMobileGutterRow {
                    SettingsIcon("exclamationmark.triangle").foregroundStyle(theme.colors.label2).accessibilityHidden(true)
                } content: {
                    HStack {
                        Text(message).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                        Spacer(minLength: 8)
                        Button(String(localized: "Try Again", bundle: .module)) { Task { await model.reload() } }
                            .font(theme.type.rowTitle.weight(.medium))
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("sizing.retry")
                    }
                }
            }
        case .loaded(let info):
            loaded(info)
        }
    }

    private func names(_ info: HostSizePolicyInfo) -> TerminalSizingPresentation {
        var names = presentation ?? TerminalSizingPresentation(state: nil, selfParticipant: nil, macParticipants: [], thisDeviceID: nil)
        names.thisDeviceIsPad = CmuxMobileDevice.isPad
        names.macParticipants.formUnion(info.macParticipants)
        if names.thisDeviceID == nil { names.thisDeviceID = model.thisDeviceID }
        return names
    }

    @ViewBuilder private func loaded(_ info: HostSizePolicyInfo) -> some View {
        Section {
            Picker(selection: Binding(
                get: { info.policy.mode },
                set: { mode in
                    var policy = info.policy
                    policy.mode = mode
                    if mode == .priority, policy.order.isEmpty {
                        // Entering Priority ranks every device in sight at once.
                        policy.order = names(info).orderRows([]).map(\.token)
                    }
                    Task { await model.save(policy) }
                }
            )) {
                ForEach(HostSizeMode.allCases) { Text($0.title).tag($0) }
            } label: {
                Text("Size", bundle: .module)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("sizing.mode")
        } header: {
            Text("Terminal Size When Shared", bundle: .module)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(info.policy.mode.explanation)
                if let error = model.saveError {
                    Text(error).foregroundStyle(theme.colors.dangerText)
                }
            }
        }
        if info.policy.mode == .priority {
            let rows = names(info).orderRows(info.policy.order)
            Section {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 12) {
                        Text("\(index + 1)", bundle: .module)
                            .font(theme.type.meta.monospacedDigit())
                            .foregroundStyle(theme.colors.label2)
                            .frame(minWidth: 18)
                        SettingsIcon(row.symbol).foregroundStyle(theme.colors.label2)
                        Text(row.title)
                    }
                    .accessibilityIdentifier("sizing.order.\(index + 1)")
                }
                .onMove { source, destination in
                    var policy = info.policy
                    policy.order = TerminalSizingPresentation.reordered(rows, from: source, to: destination)
                    Task { await model.save(policy) }
                }
            } header: {
                Text("Priority Order", bundle: .module)
            }
            .environment(\.editMode, .constant(.active))
        }
    }
}

/// Settings → Terminal → Terminal Size When Shared: the phone's Macs.
struct TerminalSizingMacsPage: View {
    let store: AppStore
    @Environment(\.dynamicTypeSize) private var typeSize

    private var macs: [MacDevice] {
        MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)
    }

    var body: some View {
        List {
            Section {
                if macs.isEmpty, store.awaitsAccountData {
                    // The account's Macs are still on their way: not "No Macs.".
                    CmuxMobileGutterRow {
                        CmuxSpinner()
                    } content: {
                        Text("Loading Macs…", bundle: .module).foregroundStyle(theme.colors.label2)
                    }
                } else if macs.isEmpty {
                    Text("No Macs.", bundle: .module).foregroundStyle(theme.colors.label2).cmuxMobileTextColumn()
                }
                // Same-name Macs carry their ID tags, as on the Devices page.
                let sameNames = MacNameDisambiguation(account: store.teams)
                ForEach(macs) { mac in
                    NavigationLink(value: SettingsRoute.terminalSizingMac(mac.id)) {
                        HStack(spacing: CmuxMobileListColumn.groupedGap) {
                            SettingsIcon("laptopcomputer").foregroundStyle(theme.colors.label)
                            // The tag under the name at accessibility sizes, as on Devices: beside it,
                            // it would squeeze the name.
                            let layout = typeSize.isAccessibilitySize
                                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                : AnyLayout(HStackLayout(spacing: 6))
                            layout {
                                UnbrokenText(mac.name).foregroundStyle(theme.colors.label)
                                if let tag = sameNames.tag(for: mac.id) { MacNameTag(tag) }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } footer: {
                Text("How a terminal is sized when this \(CmuxMobileDevice.name) and other devices show it at once. Each Mac keeps its own setting.", bundle: .module)
            }
        }
        .settingsPage("Terminal Size When Shared")
    }
}

/// One Mac's sizing policy.
struct TerminalSizingMacPage: View {
    let macID: String
    let store: AppStore
    @State private var model: HostSizePolicyModel

    init(macID: String, store: AppStore, service: (any TerminalSizingService)?) {
        self.macID = macID
        self.store = store
        _model = State(initialValue: HostSizePolicyModel(macID: macID, service: service))
    }

    private var title: String {
        store.teams.flatMap(\.macs).first { $0.id == macID }?.name ?? "Mac"
    }

    var body: some View {
        List {
            HostSizePolicyEditor(model: model)
        }
        .settingsPage("\(title)")
        // Asked again when the Mac's link comes up.
        .task(id: store.macConnection[macID] == .connected) { await model.reload() }
    }
}

/// The terminal title menu's Connected Devices: the grid and why, every
/// connected viewer with the size it asks for and who sets the grid, and
/// the terminal's Mac's policy.
public struct TerminalConnectedDevicesSheet: View {
    let live: TerminalSizingLive
    @State private var model: HostSizePolicyModel
    @Environment(\.dismiss) private var dismiss

    public init(live: TerminalSizingLive, macID: String, surface: Int, service: (any TerminalSizingService)?) {
        self.live = live
        _model = State(initialValue: HostSizePolicyModel(macID: macID, surface: surface, service: service))
    }

    private var presentation: TerminalSizingPresentation {
        TerminalSizingPresentation(state: live.state, selfParticipant: live.selfParticipant,
                                   macParticipants: model.info?.macParticipants ?? [], thisDeviceID: model.thisDeviceID,
                                   thisDeviceIsPad: CmuxMobileDevice.isPad)
    }

    public var body: some View {
        NavigationStack {
            List {
                let presentation = presentation
                Section {
                    if let grid = presentation.gridTitle {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(grid).font(theme.type.rowTitle.monospacedDigit())
                            if let reason = presentation.reasonText {
                                Text(reason).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                            }
                        }
                        .accessibilityIdentifier("sizing.grid")
                    } else {
                        Text("This Mac doesn't share its terminal size yet.", bundle: .module).foregroundStyle(theme.colors.label2)
                    }
                }
                if !presentation.rows.isEmpty {
                    Section(String(localized: "Connected", bundle: .module)) {
                        ForEach(presentation.rows) { row in
                            HStack(spacing: 12) {
                                SettingsIcon(row.symbol).foregroundStyle(theme.colors.label2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.title)
                                    Text(row.detail).font(theme.type.meta.monospacedDigit()).foregroundStyle(theme.colors.label2)
                                }
                                Spacer()
                                if row.setsSize {
                                    Text("Sets size", bundle: .module).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("sizing.row.\(row.id)")
                        }
                    }
                }
                HostSizePolicyEditor(model: model, presentation: presentation)
            }
            .listStyle(.insetGrouped)
            .environment(\.defaultMinListRowHeight, theme.metrics.settingsRowHeight)
            .scrollContentBackground(.hidden)
            .background(theme.colors.bgGrouped.color.ignoresSafeArea())
            .navigationTitle(String(localized: "Connected Devices", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", bundle: .module)) { dismiss() }
                }
            }
            .task { await model.reload() }
            // The Mac's own views change as panes come and go.
            .onChange(of: live.state?.participants.map(\.id)) { _, _ in Task { await model.reload() } }
        }
    }
}
#endif
