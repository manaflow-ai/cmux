import CmuxDesignSystem
import CmuxDomain
import CmuxFeatureKit
import CmuxPagedList
import SwiftUI

/// The Workspaces tab's root: every connected Mac's workspaces, most recent activity first, with
/// a Mac filter and New Workspace in the toolbar.
public struct WorkspacesScreen: View {
    let workspaces: any WorkspaceRepository
    let macs: any MacDirectory
    let open: @MainActor (Workspace) -> Void
    let connectMac: @MainActor () -> Void
    @State private var macFilter: Mac.ID?
    @State private var failure: UserFacingError?
    @State private var isCreating = false

    public init(
        workspaces: any WorkspaceRepository,
        macs: any MacDirectory,
        open: @escaping @MainActor (Workspace) -> Void,
        connectMac: @escaping @MainActor () -> Void
    ) {
        self.workspaces = workspaces
        self.macs = macs
        self.open = open
        self.connectMac = connectMac
    }

    public var body: some View {
        WorkspaceListView(
            workspaces: workspaces, macs: macs, query: WorkspaceQuery(macID: macFilter),
            open: open, connectMac: connectMac, create: create, isCreating: isCreating, report: { failure = $0 }
        )
        // A new query is a new list: its own pages, window and scroll position.
        .id(macFilter)
        .background(Palette.bg)
        .navigationTitle("Workspaces")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if macs.macs.count > 1 {
                    Menu {
                        Picker("Mac", selection: $macFilter) {
                            Text("All Macs").tag(Mac.ID?.none)
                            ForEach(macs.macs) { mac in
                                Text(mac.name).tag(Mac.ID?.some(mac.id))
                            }
                        }
                    } label: {
                        Image(systemName: macFilter == nil ? "desktopcomputer" : "line.3.horizontal.decrease")
                    }
                    .accessibilityLabel("Filter by Mac")
                    .accessibilityIdentifier("workspaces.filter")
                }
                newWorkspaceButton
            }
        }
        .alert(failure?.title ?? "", isPresented: failureShown, presenting: failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            if let message = failure.message { Text(message) }
        }
    }

    /// One connected Mac: a tap creates there at once. Several: a tap creates on the filtered (or
    /// first connected) Mac, and holding the button offers the others.
    @ViewBuilder private var newWorkspaceButton: some View {
        let connected = macs.connected
        if connected.count > 1 {
            Menu {
                ForEach(connected) { mac in
                    Button(mac.name, systemImage: "desktopcomputer") { create(on: mac.id) }
                }
            } label: {
                Image(systemName: "plus")
            } primaryAction: {
                create()
            }
            .disabled(isCreating)
            .accessibilityLabel("New Workspace")
            .accessibilityIdentifier("workspaces.new")
        } else {
            Button {
                create()
            } label: {
                Image(systemName: "plus")
            }
            .disabled(isCreating || connected.isEmpty)
            .accessibilityLabel("New Workspace")
            .accessibilityIdentifier("workspaces.new")
        }
    }

    private var failureShown: Binding<Bool> {
        Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
    }

    private func create() {
        let connected = macs.connected
        let target = connected.first { $0.id == macFilter } ?? connected.first
        guard let target else { return }
        create(on: target.id)
    }

    private func create(on macID: Mac.ID) {
        guard !isCreating else { return }
        isCreating = true
        Task {
            defer { isCreating = false }
            do throws(UserFacingError) {
                let workspace = try await workspaces.create(on: macID)
                Haptics.send()
                open(workspace)
            } catch {
                Haptics.error()
                failure = error
            }
        }
    }
}

/// The paged list for one query. Kept apart from the screen so changing the Mac filter rebuilds
/// only the list.
private struct WorkspaceListView: View {
    let workspaces: any WorkspaceRepository
    let macs: any MacDirectory
    let open: @MainActor (Workspace) -> Void
    let connectMac: @MainActor () -> Void
    let create: @MainActor () -> Void
    let isCreating: Bool
    let report: @MainActor (UserFacingError) -> Void
    @State private var feed: PagedFeed<Workspace>
    @State private var renaming: Workspace?
    @State private var newName = ""

    init(
        workspaces: any WorkspaceRepository, macs: any MacDirectory, query: WorkspaceQuery,
        open: @escaping @MainActor (Workspace) -> Void, connectMac: @escaping @MainActor () -> Void,
        create: @escaping @MainActor () -> Void, isCreating: Bool, report: @escaping @MainActor (UserFacingError) -> Void
    ) {
        self.workspaces = workspaces
        self.macs = macs
        self.open = open
        self.connectMac = connectMac
        self.create = create
        self.isCreating = isCreating
        self.report = report
        _feed = State(initialValue: PagedFeed<Workspace>(workspaces.list(query)))
    }

    var body: some View {
        PagedList(feed.model) { workspace in
            WorkspaceRow(workspace: workspace, showsMac: macs.macs.count > 1)
                .contextMenu {
                    Button("Rename", systemImage: "pencil") {
                        newName = workspace.name
                        renaming = workspace
                    }
                    Button("Close", systemImage: "xmark", role: .destructive) { close(workspace) }
                }
        } empty: {
            emptyState
        }
        .pagedOnSelect { open($0) }
        .pagedSwipeActions { workspace in
            [
                PagedListAction("Close", systemImage: "xmark", tint: Palette.danger.color, removesRow: true) { close(workspace) },
                PagedListAction("Rename", systemImage: "pencil", tint: Palette.offline.color) {
                    newName = workspace.name
                    renaming = workspace
                },
            ]
        }
        .pagedLabels(loading: "Loading workspaces…", failure: "Couldn't load workspaces")
        .pagedRefresh {
            await macs.refresh()
            await feed.refresh()
        }
        .pagedIdentifier("workspaces.list")
        .task { await feed.run() }
        .alert("Rename Workspace", isPresented: renameShown) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                guard let workspace = renaming else { return }
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                Task {
                    do throws(UserFacingError) { try await workspaces.rename(workspace.id, to: name) } catch { report(error) }
                }
            }
        }
    }

    /// Why the list is empty decides what it says: no Mac at all, no Mac connected, or no workspaces.
    @ViewBuilder private var emptyState: some View {
        if macs.macs.isEmpty {
            EmptyStateView(
                symbol: "desktopcomputer",
                title: "Connect your Mac",
                message: "Open cmux on your Mac and sign in with this account. It shows up here on its own.",
                primary: StateAction("How to Connect") { connectMac() }
            )
        } else if macs.connected.isEmpty {
            EmptyStateView(
                symbol: "desktopcomputer.trianglebadge.exclamationmark",
                title: "No Mac connected",
                message: "Your workspaces show up when one of your Macs is online with cmux open.",
                secondary: StateAction("Show My Macs") { connectMac() }
            )
        } else {
            EmptyStateView(
                symbol: "square.stack.3d.up",
                title: "No workspaces",
                message: "Create one on your Mac or start one here.",
                primary: StateAction("New Workspace", isLoading: isCreating) { create() }
            )
        }
    }

    private var renameShown: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private func close(_ workspace: Workspace) {
        Task {
            do throws(UserFacingError) { try await workspaces.close(workspace.id) } catch { report(error) }
        }
    }
}

/// One workspace: a gutter mark for its state, its name and time, then what its agent is doing
/// (or its tabs and Mac when nothing is).
struct WorkspaceRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let workspace: Workspace
    let showsMac: Bool

    var body: some View {
        GutterRow(column: .plain(dynamicTypeSize)) {
            mark
        } content: {
            RowText(
                title: workspace.name,
                detail: workspace.lastActivity.map { RelativeTime.text(for: $0) },
                subtitle: statusLine,
                isStrong: workspace.needsYou
            )
        }
        .padding(.trailing, Spacing.l)
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("workspaces.row.\(workspace.id)")
    }

    @ViewBuilder private var mark: some View {
        switch workspace.status {
        case .needsYou: StatusDot(.needsYou, size: Sizing.unreadDot)
        case .working: Spinner(size: 14)
        case .finished: StatusDot(.unread)
        case .idle:
            if let colorHex = workspace.colorHex {
                Circle().fill(Palette.team(hex: colorHex)).frame(width: Sizing.statusDot, height: Sizing.statusDot)
                    .accessibilityHidden(true)
            }
        }
    }

    private var statusLine: String {
        let place = showsMac ? workspace.macName : nil
        let line: String
        switch workspace.status {
        case let .needsYou(agent, ask): line = join("\(agent) is waiting", ask)
        case let .working(agent, task): line = join("\(agent) is working", task)
        case let .finished(agent, summary): line = join("\(agent) finished", summary)
        case .idle: line = workspace.tabs.count == 1 ? "1 tab" : "\(workspace.tabs.count) tabs"
        }
        return join(line, place)
    }

    private func join(_ first: String, _ second: String?) -> String {
        guard let second, !second.isEmpty else { return first }
        return "\(first) · \(second)"
    }
}
