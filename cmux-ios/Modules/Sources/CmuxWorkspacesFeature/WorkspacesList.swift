import CmuxDesignSystem
import CmuxDomain
import CmuxFeatureKit
import CmuxPagedList
import SwiftUI

/// What the list is doing, for the screen's subtitle.
enum WorkspacesListStatus: Equatable {
    case current
    /// A refresh has been running long enough to say so.
    case updating
    /// The last refresh failed: the rows are the last ones known.
    case stale
}

/// The Workspaces list: a paged feed of the workspaces the query matches, in sections (Needs You,
/// Pinned, the rest by group or folder, then a folded line per Mac that is not connected).
struct WorkspacesListView: View {
    let workspaces: any WorkspaceRepository
    let macs: any MacDirectory
    let query: WorkspaceQuery
    /// The Mac a new workspace opens on, for the empty state's button.
    let target: Mac?
    let actions: WorkspacesActions
    @Binding var scope: Mac.ID?
    @Binding var status: WorkspacesListStatus
    let connectMac: @MainActor () -> Void

    /// The feed on screen, and the one a changed query is still reading its first page for: the
    /// rows shown stay until the new ones are there.
    @State private var feed: PagedFeed<Workspace>?
    @State private var incoming: PagedFeed<Workspace>?
    /// The query each of the two reads.
    @State private var feedKey: String?
    @State private var unfolded: Set<Mac.ID> = []
    /// Groups the person folded or unfolded here, for a Mac that does not keep that itself.
    @State private var groupOpen: [WorkspaceGroup.ID: Bool] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .task(id: queryKey) { await read() }
            .onChange(of: incoming?.model.phase) { _, phase in
                guard let incoming, let phase, phase != .loading else { return }
                feed = incoming
                self.incoming = nil
            }
            .task(id: feed?.model.refreshing) {
                // Say "Updating…" only when a refresh is slow, not on every one.
                guard feed?.model.refreshing == true else { return }
                try? await Task.sleep(for: .milliseconds(1500))
                if !Task.isCancelled { status = .updating }
            }
            .onChange(of: restingStatus, initial: true) { _, resting in
                if let resting { status = resting }
            }
    }

    private var queryKey: String { "\(query.macID ?? "")|\(query.grouping.rawValue)|\(query.search)" }

    /// The status when no refresh runs. Nil while one does (the task above decides).
    private var restingStatus: WorkspacesListStatus? {
        guard let model = feed?.model else { return .current }
        if model.refreshing { return nil }
        return model.refreshFailure == nil ? .current : .stale
    }

    /// Reads the query's list. Coming back to the tab reads the same feed again, over the rows it
    /// shows; a changed query gets a feed of its own.
    private func read() async {
        if let feed, feedKey == queryKey, incoming == nil {
            await feed.run()
            return
        }
        let next = PagedFeed<Workspace>(workspaces.list(query))
        feedKey = queryKey
        if feed == nil { feed = next } else { incoming = next }
        await next.run()
    }

    @ViewBuilder private var content: some View {
        if let feed {
            if feed.model.items.isEmpty, feed.model.phase == .loading {
                WorkspacesSkeleton()
            } else if feed.model.items.isEmpty, case .failed = feed.model.phase {
                WorkspacesLoadFailure { await feed.model.retry() }
            } else {
                list(feed).id(ObjectIdentifier(feed))
                    // Under the bars, as the old list: UIKit insets the rows by them, the bar
                    // follows the scrolling and the search field tucks away.
                    .pullDownSearchList(feed.model.items.isEmpty ? .empty : .rows)
            }
        } else {
            WorkspacesSkeleton()
        }
    }

    private func plan(_ items: [Workspace], isComplete: Bool, isAtStart: Bool, now: Date) -> WorkspacesPlan {
        let all = macs.macs
        let scoped = all.filter { query.macID == nil || $0.id == query.macID }
        let connected = scoped.filter(\.link.isConnected)
        var input = WorkspacesPlan.Input(items: items, macs: all, scope: query.macID)
        input.isSearching = !query.search.isEmpty
        input.grouping = query.grouping
        input.unfolded = unfolded
        input.isComplete = isComplete
        input.isAtStart = isAtStart
        input.hasSidebarOrder = !connected.isEmpty && connected.allSatisfy { actions.capabilities(on: $0.id).hasSidebarOrder }
        input.groups = query.macID.map { actions.capabilities(on: $0).groups } ?? []
        input.presence = Dictionary(uniqueKeysWithValues: scoped.map { ($0.id, WorkspaceStamp.presence($0, now: now)) })
        input.groupOpen = groupOpen
        return WorkspacesPlan(input)
    }

    private func list(_ feed: PagedFeed<Workspace>) -> some View {
        let model = feed.model
        let now = Date.now
        let plan = plan(model.items, isComplete: model.edge == .end, isAtStart: model.newerEdge == .end, now: now)
        let isStale = model.refreshFailure != nil
        let heads = headActions
        var list = PagedList(model, sections: { _ in plan.sections }) { workspace in
            let isOffline = plan.offline.contains(workspace.macID)
            WorkspaceRow(workspace: workspace, isOffline: isOffline, showsMac: plan.showsMac, isStale: isStale)
                .contextMenu { menu(workspace, isOffline: isOffline, items: model.items) }
        } empty: {
            WorkspacesEmptyState(
                kind: emptyKind(plan, now: now),
                create: { if let target { actions.create(WorkspaceRequest(macID: target.id)) } },
                connect: connectMac,
                retry: { Task { await macs.refresh() } }
            )
        }
        .pagedSectionHeader { head in
            if let drawn = head.info?.base as? WorkspacesHead {
                WorkspacesHeadView(head: drawn, actions: heads)
            }
        }
        .pagedSectionSpacing(0)
        .pagedOnSelect(selectable: { !$0.isCreating }) { workspace in
            if plan.offline.contains(workspace.macID) {
                Haptics.warning()
                actions.offlineNotice = workspace
            } else {
                actions.show(workspace)
            }
        }
        .pagedSwipeActions(allowsFullSwipe: false) { workspace in
            swipeActions(workspace, isOffline: plan.offline.contains(workspace.macID))
        }
        .pagedLabels(loading: "Loading workspaces…", failure: "Couldn't load workspaces")
        .pagedRefresh {
            await macs.refresh()
            await feed.refresh()
        }
        .pagedIdentifier("workspaces.list")
        if plan.allAsleep, query.search.isEmpty, !model.items.isEmpty {
            list = list.pagedHeader { WorkspacesAsleepHeader() }
        }
        return list
    }

    // MARK: Rows

    /// Trailing only: Close, then Rename.
    private func swipeActions(_ workspace: Workspace, isOffline: Bool) -> [PagedListAction] {
        guard !isOffline, !workspace.isCreating else { return [] }
        var swipe: [PagedListAction] = []
        if workspace.actions.contains(.close) {
            swipe.append(PagedListAction("Close", systemImage: "xmark", tint: Palette.danger.color) { actions.closing = workspace })
        }
        if workspace.actions.contains(.rename) {
            swipe.append(PagedListAction("Rename", systemImage: "pencil", tint: Color(.systemGray)) { actions.ask(.rename(workspace)) })
        }
        return swipe
    }

    private func menu(_ workspace: Workspace, isOffline: Bool, items: [Workspace]) -> WorkspaceMenu {
        // The workspaces a move or a merge can name: the ones next to it, of its Mac and its group.
        let others = items.lazy.filter {
            $0.id != workspace.id && $0.macID == workspace.macID && $0.listGroup?.id == workspace.listGroup?.id
        }.prefix(WorkspaceMenu.othersLimit)
        return WorkspaceMenu(
            workspace: workspace, isOffline: isOffline, showsAllMacs: query.macID == nil, others: Array(others),
            groups: actions.capabilities(on: workspace.macID).groups, actions: actions,
            showMac: { id in
                Haptics.selection()
                withAnimation(Motion.resolved(Motion.smooth, reduceMotion: reduceMotion)) { scope = id }
            }
        )
    }

    // MARK: Heads

    private var headActions: WorkspacesHeadActions {
        WorkspacesHeadActions(
            toggleGroup: { group, macID, open in toggle(group, on: macID, open: open) },
            toggleFold: { fold in
                Haptics.selection()
                withAnimation(Motion.resolved(Motion.smooth, reduceMotion: reduceMotion)) {
                    if unfolded.contains(fold.macID) { unfolded.remove(fold.macID) } else { unfolded.insert(fold.macID) }
                }
            },
            reach: { fold in
                if fold.reason == .failed {
                    Task { await macs.refresh() }
                } else {
                    connectMac()
                }
            },
            groupMenu: { group, macID, isOpen in
                guard actions.capabilities(on: macID).canGroup else { return nil }
                return WorkspaceGroupMenu(group: group, macID: macID, macName: macs.mac(macID)?.name ?? "your Mac", isOpen: isOpen,
                                          actions: actions, toggle: { toggle(group, on: macID, open: !isOpen) })
            }
        )
    }

    /// Folds or unfolds a group: on the Mac when it takes group edits (the list follows the Mac),
    /// else on this phone only.
    private func toggle(_ group: WorkspaceGroup, on macID: Mac.ID, open: Bool) {
        Haptics.selection()
        if actions.capabilities(on: macID).canGroup {
            actions.apply(.setCollapsed(group.id, !open), on: macID)
        } else {
            withAnimation(Motion.resolved(Motion.smooth, reduceMotion: reduceMotion)) { groupOpen[group.id] = open }
        }
    }

    // MARK: Empty

    private func emptyKind(_ plan: WorkspacesPlan, now: Date) -> WorkspacesEmptyState.Kind {
        if !query.search.isEmpty { return .search(query.search) }
        if let id = query.macID, let mac = macs.mac(id) {
            switch mac.link {
            case .offline: return .macOffline(name: mac.name, presence: WorkspaceStamp.presence(mac, now: now))
            case .trouble: return .macFailed(name: mac.name)
            case .waitingForApproval: return .macNotConnected(name: mac.name)
            case .connecting: return .macConnecting(name: mac.name)
            case .connected: return .macEmpty(name: mac.name, canCreate: !actions.capabilities(on: mac.id).kinds.isEmpty)
            }
        }
        if plan.allAsleep { return .asleep }
        if let target { return .none(target: target.name) }
        if let connecting = macs.macs.first(where: { $0.link == .connecting }) { return .macConnecting(name: connecting.name) }
        return .noneYet
    }
}
