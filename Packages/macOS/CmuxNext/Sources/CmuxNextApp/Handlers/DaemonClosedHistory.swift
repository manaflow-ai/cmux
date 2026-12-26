import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowserHistory
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextWindowRules
import Foundation

/// Recently closed items as the daemon records them (`closed-history-v2`, single shared path for Cmd-Shift-T and lists).
@MainActor
enum DaemonClosedHistory {
    struct Entry {
        var item: ClosedItem
        var daemon: DaemonService
    }

    /// The closed items of `kinds` here, newest first (`excludingClaimed`: a reopen's pick, which skips in-flight reopens
    /// and takes another of the person's Macs' only while the window shows a workspace of that Mac).
    static func entries(_ kinds: Set<ClosedItem.Kind>, in services: AppServices, excludingClaimed: Bool = false) -> [Entry] {
        services.machines.reopenCoordinator.collectEntries(from: reopenMachines(services.machines, shown: excludingClaimed ? services.windows.active?.state.workspaceID : nil), kinds: kinds, excludingClaimed: excludingClaimed,
                                                           make: Entry.init, closedAtMs: \.item.closedAtMs)
    }

    /// The machines a reopen picks from in a window that shows `workspace`: with it, the other Mac that holds it.
    static func reopenMachines(_ machines: MachineRegistry, shown workspace: String?) -> [DaemonService] {
        let shown = workspace.flatMap(machines.daemon(forWorkspace:))
        return machines.daemons + (shown.map { MachineUse.act.reaches(machineID: $0.machineID) ? [] : [$0] } ?? [])
    }

    static func historyID(_ id: String) -> String { ClosedHistoryRules.historyID(id) }
    static func daemonID(fromHistoryID id: String) -> String? { ClosedHistoryRules.daemonID(fromHistoryID: id) }
    nonisolated static func newestOnce<T>(_ closed: [T], _ item: (T) -> (item: ClosedItem, machine: String)) -> [T] { ClosedHistoryRules.newestOnce(closed, item) }
    nonisolated static func closes<T>(of target: T, among closed: [T], _ item: (T) -> (item: ClosedItem, machine: String)) -> [T] { ClosedHistoryRules.closes(of: target, among: closed, item) }

    /// True when some connected daemon records closed history.
    static func isServed(in services: AppServices) -> Bool {
        services.machines.daemons.contains { $0.store.servesStateResources }
    }

    /// Every kind of closed item: tabs, screens, workspaces and windows.
    static let allKinds: Set<ClosedItem.Kind> = [.tab, .screen, .workspace, .window]

    /// This install's window record id (`install/window`) of `windowID`, nil without an install id.
    static func recordID(window windowID: String, in services: AppServices) -> String? {
        guard let install = try? services.cloud.localDeviceID() else { return nil }
        return install + "/" + windowID
    }

    /// Owner facts for Cmd-Shift-T window scoping (reopen-closed.md 4).
    private static func ownerFacts(_ entry: Entry, installs: [String], shown: String?, in services: AppServices) -> WindowRules.OwnerFacts {
        let registry = services.windows.registry.value
        let recorded = entry.daemon.isLocal ? entry.item.window.flatMap { CloudInstallIDs.windowID($0, installs: installs) } : nil
        let workspace = entry.item.workspaceID.flatMap { entry.daemon.store.workspace(resourceID: $0) }
        return WindowRules.OwnerFacts(kind: entry.item.kind, local: entry.daemon.isLocal, recordedWindow: recorded,
                                      recordedOpen: recorded.flatMap { registry.window($0) }.map(\.isOpen),
                                      workspaceWindow: workspace.flatMap { registry.owner(of: $0.id) }, shownHere: workspace.map { $0.id == shown } ?? false)
    }

    /// Cmd-Shift-T's newest unclaimed group owned by `window` (or no live window).
    static func newest(for window: String?, in services: AppServices) -> Entry? {
        let all = entries(allKinds, in: services, excludingClaimed: true), installs = services.cloud.installIDs.all()
        let shown = window.flatMap { services.windows.controller(for: $0)?.state.workspaceID } // a view-only window has no record (closed::owner)
        let index = WindowRules().newestClosed(all.map { ownerFacts($0, installs: installs, shown: shown, in: services) }, window: window)
        return index.flatMap { all.indices.contains($0) ? all[$0] : nil }
    }

    /// Reopens the item `pick` chooses, waiting in FIFO order behind any in-flight closes or queued reopens.
    static func reopenNext(in services: AppServices, pick: @escaping @MainActor () -> Entry?, onEmpty: @escaping @MainActor () -> ActionWorkFailure?) {
        services.machines.reopenCoordinator.dispatchReopen(track: services.registry.track, pick: pick, key: { ($0.daemon.machineID, $0.item.id) }, shown: { standIn(for: $0, services: services) },
                                                           performClaimed: { await performClaimedReopen($0, shown: $1, services: services) }, onEmpty: onEmpty)
    }

    /// The entry with id `id` on any daemon.
    static func entry(_ id: String, in services: AppServices) -> Entry? {
        entries(allKinds, in: services).first { $0.item.id == id }
    }

    /// The newest recorded delete of personal workspace group `id`, if a daemon serves one (Ungroup and Delete Group record the group).
    static func groupEntry(_ id: String, in services: AppServices) -> Entry? {
        entries([.workspace], in: services).first { $0.item.group?.id == id }
    }

    static func reopen(_ entry: Entry, services: AppServices) {
        guard services.machines.reopenCoordinator.tryClaim(machineID: entry.daemon.machineID, itemID: entry.item.id) else { return }
        let shown = standIn(for: entry, services: services)
        services.registry.track(Task { @MainActor in await performClaimedReopen(entry, shown: shown, services: services) })
    }

    /// A reopened tab's stand-in, in its pane's strip at the tab's old slot and selected, in the caller's turn (`ReopenedTabCommand`, tab-close/reopen-in-turn); nil when nothing stands in for it: the tab then shows once the daemon lists it.
    private static func standIn(for entry: Entry, services: AppServices) -> ReopenedTabCommand.Pending? {
        guard ActionRunScope.viewChangeAllowed(), let command = ReopenedTabCommand(reopening: entry.item, on: entry.daemon), let controller = services.paneController(for: command.pane) else { return nil }
        let open = NewTabSuccession.begin(after: command.anchor, rejoining: command.group, in: command.pane, services: services), pending = command.intendNow(on: entry.daemon) // the open first: it lists the pane's tabs before the stand-in is one
        NewTabSuccession.made(pending.surface, in: command.pane, by: open); controller.selectWhenReported(surface: pending.surface); return pending
    }

    private static func performClaimedReopen(_ entry: Entry, shown: ReopenedTabCommand.Pending?, services: AppServices) async -> ActionWorkFailure? {
        let daemon = entry.daemon, item = entry.item, coordinator = services.machines.reopenCoordinator
        var landed = false; defer { if !landed { shown?.failed() } } // a reopen that failed or never ran takes its stand-in back
        let pane = item.paneID.flatMap(daemon.store.pane(resourceID:))
        let clock = ContinuousClock(), start = clock.now; if daemon.isLocal { services.cache.pageRequests.closedHistories.expect(item) }
        var claimSucceeded = false, tabReopenActive = false
        defer {
            if tabReopenActive { coordinator.endTabReopen(machineID: daemon.machineID) }
            coordinator.finishClaim(machineID: daemon.machineID, itemID: item.id, succeeded: claimSucceeded, stillPresent: daemon.store.closedItems.contains { $0.id == item.id })
        }
        guard let connection = daemon.connection else { return ActionWorkFailure(MiscHandlerStrings.daemonOffline) }
        let reopened: StateResourceClient.ReopenedItem, holds = PendingWorkspaceRows.shared.reopens
        let hold = (item.kind == .workspace || item.kind == .window) ? holds.hold(daemon: daemon, workspaces: Set(daemon.store.workspaces.map(\.id))) : nil
        do {
            reopened = try await coordinator.runOnReopenLane(machineID: daemon.machineID) {
                if item.kind == .tab, let wsID = item.workspaceID, let ws = daemon.store.workspace(resourceID: wsID) {
                    for content in services.windows.controllers.flatMap(\.mountedContents) where content.workspace === ws {
                        content.applyLayoutIfChanged(); content.layoutModel.discardLandedCloseSizes()
                    }
                }
                await coordinator.waitForPendingCloseSizing(machineID: daemon.machineID)
                try Task.checkCancellation()
                if item.kind == .tab { coordinator.beginTabReopen(machineID: daemon.machineID) }
                do { return try await connection.state.reopenClosed(item.id) } catch {
                    if item.kind == .tab { coordinator.endTabReopen(machineID: daemon.machineID) }
                    throw error
                }
            }
            claimSucceeded = true; tabReopenActive = (item.kind == .tab)
            if let hold { holds.release(hold, after: { _ = await daemon.appliedThroughReply(on: connection, after: "reopen placed") }, catchingUp: { [doc = services.sidebarDoc] in doc.catchingUp }) }
            // Where a slow restore spends its time (nxdog52: the first Cmd-Z took over 2 s).
            let reply = start.duration(to: clock.now), tabs = reopened.tabIDs, undo = services.closedTabs?.undoToasts
            undo?.lastReopen = ReopenTiming(id: item.id, tabs: tabs.map(\.rawValue), reply: reply)
            // task-owner: CloseUndoToasts.reopenWatch (the next reopen cancels it); event-driven
            undo?.reopenWatch?.cancel()
            undo?.reopenWatch = Task { @MainActor [weak undo] in
                await daemon.appliedThroughReply(on: connection, after: "reopen closed")
                let inStore = { tabs.allSatisfy { daemon.store.tab(resourceID: $0) != nil } }
                undo?.lastReopen?.applied = start.duration(to: clock.now)
                undo?.lastReopen?.tabsInStoreAtApplied = inStore()
                // When the reopened tabs reach the store (nxdog54: the first restore only after another event).
                for await present in ObservationStream({ inStore() }) where present {
                    undo?.lastReopen?.tabsArrived = start.duration(to: clock.now)
                    return
                }
            }
        } catch {
            if let hold { holds.release(hold) }
            if case DaemonError.command(_, _, let code, _, _) = error, code == "resource.not_found" { claimSucceeded = true }
            daemon.logger.error("closed.reopen failed: \(String(describing: error), privacy: .public)")
            services.cache.pageRequests.closedHistories.drop(item)
            if item.kind == .workspace, item.group == nil, case DaemonError.command(_, _, let code, _, _) = error, code == "resource.not_found" {
                services.registry.refuse(RefusalStrings.noRecentlyClosedWorkspace); return ActionWorkFailure(refusal: .unavailable, reason: RefusalStrings.noRecentlyClosedWorkspace)
            }
            return "closed.reopen: \(error)"
        }
        // A reopened workspace group forms again in the sidebar; no window changes what it shows.
        if item.group != nil { return nil }
        // A closed window: the app shows it again with the workspaces it kept.
        if item.kind == .window {
            let windowID = reopened.window?.split(separator: "/", maxSplits: 1).last.map(String.init)
            if let windowID, services.windows.reopenClosedWindow(id: windowID) { return nil }
            let reason = RefusalStrings.noWindow(windowID ?? item.id); services.registry.refuse(reason)
            return ActionWorkFailure(refusal: .unavailable, reason: reason)
        }
        if let shown { // its tab has the stand-in's cell; the swap moved the selection with it (NewTabSuccession), and a pane still on the stand-in follows it
            landed = true; let made = await shown.landed(reopened.tabIDs.first)
            if let made, let pane, let controller = services.paneController(for: pane), (controller.successor ?? controller).stripModel.selectedID?.rawValue == shown.tab { controller.selectWhenReported(surface: made) }
            return nil
        }
        if item.kind == .tab, let tab = reopened.tabIDs.first, let pane, let controller = services.paneController(for: pane) {
            controller.selectWhenReported(tab: tab.rawValue); await daemon.appliedThroughReply(on: connection, after: "reopen closed")
            return nil
        }
        await daemon.appliedThroughReply(on: connection, after: "reopen closed")
        if item.kind == .workspace {
            if let id = reopened.workspaceID,
               let workspace = await daemon.store.workspace(afterReopen: id, clock: daemon.reopenClock) {
                services.windows.reveal(workspaceID: workspace)
                return nil
            } else {
                let reason = RefusalStrings.noWorkspace(reopened.workspaceID?.rawValue ?? item.id)
                daemon.logger.error("closed.reopen timed out waiting for its workspace: \(item.id, privacy: .public)"); services.registry.refuse(reason)
                return ActionWorkFailure(reason, mayHaveApplied: true)
            }
        }
        show(reopened, kind: item.kind, daemon: daemon, services: services)
        return nil
    }

    /// A deleted `window` item of this app: its closed window lets its workspaces go (nothing could reopen them otherwise).
    private static func releaseWindow(of item: ClosedItem, daemon: DaemonService, services: AppServices) {
        guard item.kind == .window, daemon.isLocal, let recorded = item.window,
              let windowID = CloudInstallIDs.windowID(recorded, installs: services.cloud.installIDs.all()) else { return }
        services.windows.releaseClosedWindow(id: windowID)
    }

    /// Sends agent-home folders of deleted closed workspaces to the Trash off the main thread.
    static func emptyAgentHomeTrash() { AgentHome.emptyStandardTrashPendingInBackground() }

    /// Deletes `entry` for good on its daemon (History's Remove, Search Tabs' forget): it cannot be reopened any more.
    static func delete(_ entry: Entry, services: AppServices) {
        let daemon = entry.daemon, id = entry.item.id
        releaseWindow(of: entry.item, daemon: daemon, services: services)
        services.registry.track(Task { @MainActor in
            guard let connection = daemon.connection else { return ActionWorkFailure(MiscHandlerStrings.daemonOffline) }
            do {
                try await connection.state.deleteClosed(id); if daemon.isLocal { emptyAgentHomeTrash() }
                return nil
            } catch DaemonError.command(_, _, let code, _, _) where code == "resource.not_found" {
                return nil // Already gone (a second Remove, or a reopen that ran first): the goal holds.
            } catch {
                daemon.logger.error("closed.delete failed: \(String(describing: error), privacy: .public)")
                return "closed.delete: \(error)"
            }
        })
    }

    /// Clears closed history at or after `since` (nil: all) on every serving daemon.
    static func clear(since: Date?, services: AppServices) {
        let sinceMs = since.map { UInt64(max(0, $0.timeIntervalSince1970 * 1000)) }
        for entry in entries([.window], in: services) where sinceMs.map({ entry.item.closedAtMs >= $0 }) ?? true {
            releaseWindow(of: entry.item, daemon: entry.daemon, services: services)
        }
        let daemons = services.machines.daemons.filter { $0.store.servesStateResources }, offline = ActionWorkFailure(MiscHandlerStrings.daemonOffline)
        guard !daemons.isEmpty else { return }
        services.registry.track(Task {
            await withTaskGroup(of: ActionWorkFailure?.self) { group in
                for daemon in daemons {
                    let connection = daemon.connection, isLocal = daemon.isLocal, logger = daemon.logger
                    group.addTask {
                        guard let connection else { return offline }
                        do { try await connection.state.deleteAllClosed(sinceMs: sinceMs); if isLocal { await emptyAgentHomeTrash() }; return nil }
                        catch { logger.error("closed.delete all failed: \(String(describing: error), privacy: .public)"); return "closed.delete: \(error)" }
                    }
                }
                var first: ActionWorkFailure?; for await failure in group where first == nil { first = failure }; return first
            }
        })
    }

    /// Shows a reopened item once the store has it.
    static func show(_ reopened: StateResourceClient.ReopenedItem, kind: ClosedItem.Kind, daemon: DaemonService, services: AppServices) {
        guard let workspaceID = reopened.workspaceID, let workspace = daemon.store.workspace(resourceID: workspaceID), let window = services.windows.active else { return }
        if window.state.workspaceID != workspace.id { services.windows.show(workspaceID: workspace.id, in: window.state) }
        switch kind {
        case .screen:
            guard let screen = workspace.screens.first(where: { $0.resourceID == reopened.screenIDs.first }),
                  let content = (services.windows.controller(for: services.windows.registry.value.owner(of: workspace.id) ?? window.state.id) ?? window).content else { return } // the window that shows it, if another lists it
            ScreenCommands.select(LayoutScreenID(screen.id), in: content)
        case .tab:
            guard let tab = reopened.tabIDs.first,
                  let pane = workspace.screens.flatMap(\.panes).first(where: { $0.tabs.contains { $0.resourceID == tab } }),
                  let controller = services.paneController(for: pane) else { return }
            controller.selectWhenReported(tab: tab.rawValue)
        case .workspace, .window:
            break
        }
    }
}
