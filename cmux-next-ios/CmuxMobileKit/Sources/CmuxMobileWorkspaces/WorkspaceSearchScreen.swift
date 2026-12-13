#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The Search tab's page (the tab bar's separate search tab, `Tab(role: .search)`): every Mac's
/// workspaces, searched as the Workspaces list searches them (``WorkspaceSearchResults``). The
/// search field is the tab's own (`.searchable` on the page, which iOS 26 draws in the bottom bar
/// in place of the tabs while the tab is selected); this page lists what it finds.
///
/// A tapped row opens the workspace on Workspaces (`open`), as a tap on its Workspaces row does.
public struct WorkspaceSearchScreen: View {
    let store: AppStore
    let query: String
    let open: (Workspace, WorkspaceStatus) -> Void
    @State private var macText = MacFilterMemo()
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(store: AppStore, query: String, open: @escaping (Workspace, WorkspaceStatus) -> Void) {
        self.store = store
        self.query = query
        self.open = open
    }

    private var macs: [MacDevice] { macText.roster(store.activeTeam, connection: store.macConnection).visible }

    private var results: WorkspaceSearchResults {
        let macs = macs
        let phases: [String: MacDataMachine.Phase]? = store.tracksMacData
            ? Dictionary(macs.map { ($0.id, store.macDataPhase($0.id)) }, uniquingKeysWith: { first, _ in first })
            : nil
        return WorkspaceSearchResults(
            macs: macs, workspaces: store.workspaces, query: query,
            context: WorkspaceInbox.Context(pending: store.pendingWorkspaceIDs, seenAt: store.seenAt, phases: phases))
    }

    public var body: some View {
        let results = results
        List {
            ForEach(results.sections) { section in
                Section {
                    ForEach(section.rows) { row in
                        resultRow(row)
                    }
                } header: {
                    Text(section.title)
                        .accessibilityIdentifier("search.section.\(section.kind.rawValue)")
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.immediately)
        .scrollContentBackground(.hidden)
        .background(theme.colors.bg.color.ignoresSafeArea())
        .overlay { emptyState(results) }
        .accessibilityIdentifier("search.results")
        .animation(theme.motion.smooth.animation.unlessReduceMotion, value: results.sections.map(\.rows.count))
    }

    private func resultRow(_ row: WorkspaceSearchResults.Row) -> some View {
        Button {
            open(row.workspace, row.status)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                WorkspaceRow(workspace: row.workspace, status: row.status, macName: row.macName,
                             offlineMacName: row.offlineMacName)
                if let chat = row.matchedChat {
                    Label(chat, systemImage: "bubble.left")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.leading, WorkspaceRow.textLeading(typeSize))
                        .accessibilityLabel("Matched chat: \(chat)")
                }
            }
        }
        .buttonStyle(RowPressStyle())
        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 16))
        .listRowBackground(Color.clear)
        .alignmentGuide(.listRowSeparatorLeading) { _ in WorkspaceRow.textLeading(typeSize) }
        .accessibilityIdentifier("search.row.\(row.workspace.id)")
    }

    @ViewBuilder private func emptyState(_ results: WorkspaceSearchResults) -> some View {
        if results.isEmpty {
            if results.isSearching {
                ContentUnavailableView.search(text: results.query)
                    .accessibilityIdentifier("search.empty.noResults")
            } else {
                ContentUnavailableView(
                    "Search Workspaces", systemImage: "magnifyingglass",
                    description: Text("Find a workspace on any of your Macs by its name, branch, folder, Mac or agent chat."))
                    .accessibilityIdentifier("search.empty.prompt")
            }
        }
    }
}
#endif
