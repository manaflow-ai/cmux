import AppKit
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextWindowRules

/// The workspace closes that take several at once: Close Other Workspaces,
/// Close Workspaces Above and Below, Close Others in Group, Close All Workspaces (one window) and
/// Close All Workspaces in All Windows. One rule for all of them
/// (RECOVERABLE-BY-DEFAULT, Lawrence 2026-10-07): they run at once, and a
/// person's gesture that closes two or more gets "Closed N workspaces"
/// with Undo in a window that stays open (`WorkspaceGroupClose.reopen`). They ask first
/// (`DestructiveConfirmation`) when a terminal in them runs a program and
/// `app.warnBeforeClosingTab` is on, or when two or more close and no window
/// stays open to show the undo (the window closes with its last workspace,
/// WindowRegistry); Reopen Closed Workspace and History still have them.
@MainActor
enum WorkspaceBulkClose {
    typealias Member = (WorkspaceModel, DaemonService)
    /// Every bulk close (cmux-window-rules `workspaces::BULK_CLOSES`).
    static var ids: [ActionID] { WindowRules().bulkCloseIDs().map { ActionID(rawValue: $0) } }

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        for id in ids { registry.bind(id, run: { invocation in try close(id, invocation, context) }) }
        // On the bottom or top row, with only Home left, or alone in its group the close has
        // nothing to close: the row is disabled with the reason and every run is refused with it.
        for id in ids {
            guard let none = nothingToClose(id) else { continue }
            context.setTargetReason(id) { invocation in
                ((try? plan(id, invocation, context))?.0.isEmpty ?? false) ? none : nil
            }
        }
    }

    /// What close `id` says when it finds nothing to close; nil when it runs anyway.
    static func nothingToClose(_ id: ActionID) -> String? {
        switch WindowRules().bulkClose(id.rawValue)?.nothingToClose {
        case "noOtherWorkspaces": RefusalStrings.noOtherWorkspacesToClose
        case "noWorkspacesBelow": RefusalStrings.noWorkspacesBelowToClose
        case "noWorkspacesAbove": RefusalStrings.noWorkspacesAboveToClose
        case "noOtherWorkspacesInGroup": RefusalStrings.noOtherWorkspacesInGroupToClose
        default: nil
        }
    }

    /// What a run of `id` closes, and the window that stays open to show its
    /// undo toast (nil when none does).
    static func plan(_ id: ActionID, _ invocation: ActionInvocation, _ context: AppActionContext) throws -> ([Member], NSWindow?) {
        let windows = context.services.windows
        let closing: [String]
        // How each close finds its workspaces is Rust's (`workspaces::bulk_close`).
        switch WindowRules().bulkClose(id.rawValue)?.plan {
        case "windowWorkspaces":
            // A row's menu closes the rows of the window that lists it.
            let owner = invocation.target.flatMap { $0.kind == .workspace ? windows.actingWindow(for: $0.id) : nil }
            closing = try windows.registry.members(of: owner ?? context.window(invocation).state.id)
        case "allWindows":
            var seen = Set<String>() // two windows on one space list a workspace each: it closes once
            closing = windows.controllers.flatMap { windows.registry.members(of: $0.state.id) }.filter { seen.insert($0).inserted }
        case "section":
            closing = try sectionWorkspaces(invocation, context)
        case "otherGroups":
            closing = try otherGroups(invocation, context).1.flatMap(\.workspaces).map(\.id.rawValue)
        case "othersInGroup":
            let workspace = try context.workspace(invocation).model
            guard let group = try WorkspaceVerbHandlers.group(of: workspace, context) else { throw ActionFailure.invalidTarget(RefusalStrings.workspaceNotInGroup) }
            closing = group.workspaces.map(\.id.rawValue).filter { $0 != workspace.id }
        case "aroundSelection":
            // Sidebar order of the window that lists the target, every machine's rows.
            let target = try context.workspace(invocation).model
            let owner = windows.actingWindow(for: target.id).flatMap(windows.controller(for:)) ?? context.activeWindow
            let order = owner?.sidebar.model.selectableWorkspaces.map(\.id.rawValue) ?? context.sidebarOrder.map(\.id)
            if order.contains(target.id) {
                // A person's run on one of several selected rows keeps the whole selection, as Chrome's
                // Close Other Tabs and Close Tabs Below do: the rows outside it, below its last, above its first.
                let kept = try WindowMembershipHandlers.rowTargets(invocation, context).map(\.id)
                closing = WorkspaceClose.keeping(Set(kept), id: id, order: order)
            } else if PinCommands(context: context).isWorkspacePinned(target) {
                closing = WorkspaceClose.aroundPinned(id: id, order: order) // Pinned draws above the list
            } else {
                throw ActionFailure.invalidTarget(RefusalStrings.workspaceNotInSidebar)
            }
        default:
            throw ActionFailure(message: RefusalStrings.describe(WindowRules.Unanswered(operation: "window_workspace_bulk_close")))
        }
        // The store's home workspace never closes (`home_not_closable`, HomeRules), and a
        // workspace with no key cannot (WorkspaceClose): they neither count nor leave.
        let members = closing.compactMap { context.services.machines.workspace(id: $0) }.filter { $0.0.key != nil && !HomeRules.isHome($0.0) }
        return (members, survivor(closing: members.map(\.0.id), context))
    }

    /// An open window that keeps a workspace after `closing` closes (the
    /// active one first): where the undo toast shows. Nil when every window closes.
    static func survivor(closing: [String], _ context: AppActionContext) -> NSWindow? {
        let windows = context.services.windows, controllers = windows.controllers
        let active = context.activeWindow.flatMap { active in controllers.firstIndex { $0 === active } }
        let members = controllers.map { windows.registry.members(of: $0.state.id) }
        // The active window first, then any that keeps a workspace (`workspaces::survivor`).
        return WindowRules().survivor(active: active, members: members, closing: closing)
            .flatMap { controllers.indices.contains($0) ? controllers[$0].window : nil }
    }

    static func close(_ id: ActionID, _ invocation: ActionInvocation, _ context: AppActionContext) throws {
        let (members, window) = try plan(id, invocation, context)
        let byGroup = WindowRules().bulkClose(id.rawValue)?.byGroup == true
        if members.isEmpty, let none = nothingToClose(id) { throw ActionFailure.invalidTarget(none) }
        if !byGroup, invocation.origin == .user, members.count > 1, let state = rowsWindow(members, context) {
            // The selection close's path: rows stay closing until the daemon answers; the toast counts what closed.
            return WorkspaceSelectionClose.close(members.map(\.0.id), in: state, context.services, asked: true)
        }
        let services = context.services
        let names = members.map { $0.0.name }
        // The groups these closes may empty (Close Others in Group's whole groups go as `PersonalGroupPin` says).
        let cleanups = WorkspaceGroupClose.closeCleanups(byGroup ? [] : members.map(\.0.id), services)
        let seen = Set(DaemonClosedHistory.entries([.workspace], in: services).map(\.item.id))
        var groups: [(String?, [String])] = [(nil, names)]
        if byGroup {
            // Each group closes as Close Workspaces in Group does (an unpinned group goes);
            // Undo reopens each group's workspaces, then its record.
            let (sidebar, others) = try otherGroups(invocation, context)
            groups = others.map { group in
                (group.id.rawValue, group.workspaces.compactMap { services.machines.workspace(id: $0.id.rawValue)?.0.name })
            }
            for group in others { sidebar.handle(.closeGroup(group.id)) }
        } else {
            WorkspaceClose.close(members)
        }
        // task-owner: one batch for this close's group cleanups, each bounded by `GroupCloseCleanup.settleLimit` and its delete
        if !cleanups.isEmpty { Task { await GroupCloseCleanup.runAll(cleanups) } }
        guard invocation.origin == .user, members.count > 1, let window else { return }
        WorkspaceGroupClose.offerUndo("workspaces-closed", closedToast(members.count), groups: groups, after: seen, in: window, services,
                                      cleanups: cleanups)
    }

    /// The one window that lists every row of `members`, or nil when they span windows.
    static func rowsWindow(_ members: [Member], _ context: AppActionContext) -> WindowState? {
        let windows = context.services.windows, registry = windows.registry.value
        let (spans, owner) = WindowRules().rowsWindow(members.map { windows.actingWindow(for: $0.0.id) })
        if spans { return nil }
        let controller = owner.flatMap(windows.controller(for:)) ?? context.activeWindow
        return controller?.state
    }

    /// The open workspaces a sidebar section lists: its workspace items (Pinned
    /// too) the active window draws (not another window's, which it leaves
    /// out: `SidebarRows.visibleLayout`), or the window's workspace list for
    /// the workspaces section.
    static func sectionWorkspaces(_ invocation: ActionInvocation, _ context: AppActionContext) throws -> [String] {
        let layout = context.services.sidebarLayout
        if let reason = context.services.sidebarDoc.layoutUnavailableReason(layout) { throw ActionFailure(message: reason) }
        let section = try SidebarSectionResolve.section(invocation.target, in: layout.document)
        switch section.content {
        case .items:
            let refs = WorkspaceLayoutRefs(machines: context.services.machines)
            let registry = context.services.windows.registry.value, window = context.activeWindow?.state.id
            return section.items.filter { item in
                window.map { !refs.ownedElsewhere(item.ref.value, window: $0, registry: registry) } ?? true
            }.compactMap { refs.workspace(for: $0.ref)?.0.id }
        case .workspaces:
            guard let window = context.activeWindow else { throw ActionFailure.invalidTarget(RefusalStrings.noWindowOpen) }
            return window.sidebar.model.selectableWorkspaces.map(\.id.rawValue)
        case .app:
            throw ActionFailure(message: RefusalStrings.sectionTakesNoWorkspaces)
        }
    }

    /// The window sidebar that lists the target group, and that window's other groups.
    static func otherGroups(_ invocation: ActionInvocation, _ context: AppActionContext) throws -> (SidebarBridge, [SidebarGroup]) {
        let group = try context.group(invocation)
        guard let first = try WorkspaceGroupHandlers.members(invocation, context).first else {
            throw ActionFailure.invalidTarget(RefusalStrings.noWorkspaceToActOn)
        }
        let sidebar = try WorkspaceVerbHandlers.sidebar(showing: first, context)
        let groups = sidebar.model.sections.flatMap(\.nodes).compactMap { node -> SidebarGroup? in
            if case .group(let listed) = node { return listed }
            return nil
        }
        guard groups.contains(where: { $0.id.rawValue == group.id.rawValue }) else { throw ActionFailure.invalidTarget(RefusalStrings.noWorkspaceToActOn) }
        return (sidebar, groups.filter { $0.id.rawValue != group.id.rawValue })
    }

    /// The question before a person's run of `id`, or nil to close at once.
    static func prompt(_ id: ActionID, _ invocation: ActionInvocation, _ context: AppActionContext, warn: Bool) async -> DestructiveConfirmation.Prompt? {
        guard let (members, window) = try? plan(id, invocation, context) else { return nil }
        let incognito = members.contains { context.services.windows.isIncognito(workspace: $0.0.id) }
        return await prompt(members, warn: warn, askWithoutUndo: window == nil, incognito: incognito, pinned: pinned(members, context.services))
    }

    /// The names of the pinned workspaces among `members`, read now (in the press's turn, before a row leaves).
    static func pinned(_ members: [Member], _ services: AppServices) -> [String] { let pins = PinCommands(context: AppActionContext(services: services)); return members.filter { pins.isWorkspacePinned($0.0) }.map(\.0.displayName) }

    /// Asks when a terminal in `members` runs a program (`warn`), a `pinned` one closes (whatever `warn` says),
    /// or two or more close and nothing can undo it (`askWithoutUndo`).
    static func prompt(_ members: [Member], warn: Bool, askWithoutUndo: Bool = false, incognito: Bool = false,
                       title: String? = nil, pinned: [String] = []) async -> DestructiveConfirmation.Prompt? {
        var programs: [String] = []
        // Every workspace's terminals are asked at once: each answers within its own short deadline.
        // task-owner: one process-info lookup per workspace, all awaited right here.
        let lookups = (warn ? members : []).map { member in Task { @MainActor in await member.1.runningProgramNames(in: member.0) } }
        for lookup in lookups { programs += await lookup.value }
        // Whether it asks, and with which title and body, is Rust's (`workspaces::close_prompt`).
        let facts = WindowRules.CloseFacts(count: members.count, programs: programs, askWithoutUndo: askWithoutUndo, incognito: incognito,
                                           titled: title != nil, pinned: pinned)
        guard let first = members.first, let prompt = WindowRules().closePrompt(facts) else { return nil }
        let heading = switch prompt.title {
        case .given: title ?? ""
        case .one: ConfirmationStrings.closeWorkspaceTitle(first.0.displayName)
        case .count(let count): String(localized: "confirm.closeWorkspaces.title", defaultValue: "Close \(count) workspaces?", table: "Handlers", bundle: .module.inAppLanguage)
        }
        let body = switch prompt.body {
        case .running(let running): ConfirmationStrings.stillRunning(running.joined(separator: ", "))
        case .pinned(let names, let running): // under "Close “name”?" the name is said already; a running program follows
            ([members.count == 1 ? ConfirmationStrings.workspaceIsPinned : ConfirmationStrings.pinnedWorkspaces(names.joined(separator: ", "))] + (running.isEmpty ? [] : [ConfirmationStrings.stillRunning(running.joined(separator: ", "))])).joined(separator: " ")
        // Incognito workspaces are never saved: nothing brings them back (WindowRegistry).
        case .noUndo(incognito: true):
            String(localized: "confirm.closeWorkspaces.noUndoIncognito",
                   defaultValue: "Incognito workspaces can’t be reopened.", table: "Handlers", bundle: .module.inAppLanguage)
        case .noUndo(incognito: false):
            String(localized: "confirm.closeWorkspaces.noUndo",
                   defaultValue: "No window stays open to undo this. Reopen Closed Workspace and History bring them back.",
                   table: "Handlers", bundle: .module.inAppLanguage)
        }
        return DestructiveConfirmation.Prompt(title: heading, body: body, button: ConfirmationStrings.close,
                                              suppresses: prompt.suppressesWarning ? CmuxConfigSnapshot.warnBeforeClosingTabPath : nil)
    }

    static func closedToast(_ count: Int) -> String {
        String(localized: "workspaces.closedToast", defaultValue: "Closed \(count) workspaces", table: "Handlers", bundle: .module.inAppLanguage)
    }
}
