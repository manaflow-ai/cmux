import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// The Workspaces tab's root: every workspace of the account's Macs, the ones that need the
/// person first, with a Mac filter, search, and New Workspace in the bar.
public struct WorkspacesScreen: View {
    private let workspaces: any WorkspaceRepository
    private let macs: any MacDirectory
    private let connectMac: @MainActor () -> Void

    /// The Mac the list is filtered to, remembered on this phone. Empty: All Macs.
    @AppStorage("cmuxMobile.workspaces.macFilter") private var storedScope = ""
    @AppStorage("cmuxMobile.workspaces.groupBy") private var storedGrouping = WorkspaceQuery.Grouping.none.rawValue
    @State private var search = ""
    /// The Mac the person chose for New Workspace, over the first connected one.
    @State private var chosenTarget: Mac.ID?
    @State private var needsYou = 0
    @State private var listStatus = WorkspacesListStatus.current
    @State private var actions: WorkspacesActions

    public init(
        workspaces: any WorkspaceRepository,
        macs: any MacDirectory,
        open: @escaping @MainActor (Workspace) -> Void,
        connectMac: @escaping @MainActor () -> Void
    ) {
        self.workspaces = workspaces
        self.macs = macs
        self.connectMac = connectMac
        _actions = State(initialValue: WorkspacesActions(workspaces: workspaces, open: open))
    }

    public var body: some View {
        content
            .background(Palette.bg.color.ignoresSafeArea())
            .navigationTitle("Workspaces")
            .navigationBarTitleDisplayMode(.inline)
            .navigationSubtitle(subtitle)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    WorkspacesFilterMenu(macs: macs.macs, scope: scope, grouping: grouping)
                    NewWorkspaceButton(target: target, choices: macs.connected, chosen: $chosenTarget, actions: actions)
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .modifier(WorkspacesDialogs(actions: actions) { id in
                macs.mac(id).map { WorkspaceStamp.presence($0, now: .now) } ?? "Offline"
            })
            .sheet(item: $actions.pickingIcon) { workspace in
                WorkspaceIconPicker(workspace: workspace) { icon in actions.apply(.setIcon(icon), to: workspace) }
            }
            .task {
                for await count in workspaces.needsYouCount() { needsYou = count }
            }
    }

    @ViewBuilder private var content: some View {
        if macs.macs.isEmpty {
            switch macs.phase {
            case .loading:
                WorkspacesSkeleton()
            case .failed:
                WorkspacesLoadFailure { await macs.refresh() }
            case .loaded:
                ConnectMacPage()
            }
        } else {
            WorkspacesListView(
                workspaces: workspaces, macs: macs,
                query: WorkspaceQuery(macID: scopedMac?.id, search: search.trimmingCharacters(in: .whitespacesAndNewlines), grouping: grouping.wrappedValue),
                target: target, actions: actions, scope: scope, status: $listStatus, connectMac: connectMac
            )
        }
    }

    // MARK: Filter

    /// The Mac the filter shows. A Mac that left the account reads as All Macs.
    private var scopedMac: Mac? { storedScope.isEmpty ? nil : macs.mac(storedScope) }

    private var scope: Binding<Mac.ID?> {
        Binding(get: { scopedMac?.id }, set: { storedScope = $0 ?? "" })
    }

    private var grouping: Binding<WorkspaceQuery.Grouping> {
        Binding(get: { WorkspaceQuery.Grouping(rawValue: storedGrouping) ?? .none }, set: { storedGrouping = $0.rawValue })
    }

    /// Where New Workspace opens: the Mac the filter shows, else the one the person chose, else
    /// the first connected Mac.
    private var target: Mac? {
        let connected = macs.connected
        if let scopedMac, scopedMac.link.isConnected { return scopedMac }
        if let chosenTarget, let chosen = connected.first(where: { $0.id == chosenTarget }) { return chosen }
        return connected.first
    }

    // MARK: Subtitle

    private var subtitle: String {
        let all = macs.macs
        guard !all.isEmpty else { return "" }
        if let scopedMac { return "\(scopedMac.name) · \(WorkspaceStamp.presence(scopedMac, now: .now))" }
        switch listStatus {
        case .updating: return "Updating…"
        case .stale: return "Couldn't refresh · last known"
        case .current: break
        }
        if needsYou > 0 { return needsYou == 1 ? "1 needs you" : "\(needsYou) need you" }
        if all.count > 1 { return "\(all.count(where: \.link.isOnline)) of \(all.count) Macs online" }
        return ""
    }
}
