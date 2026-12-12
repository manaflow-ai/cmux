import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import Foundation
import Testing

/// https://github.com/manaflow-ai/cmux/issues/44931: the sidebar workspace row's right-click menu had no Mark as Read /
/// Mark as Unread at its top level (8611011c8add moved both into Options ▸, then #19754 put Options under More).
/// Classic's row menu has them right after Pin, and its Toggle Unread key is Option-Command-U. NEXT shows the one that
/// fits the row's unread dot right after Pin, with that key. The menu comes from the app's own registry and runs
/// against a same-tree cmux-tui daemon: a click sets or clears the workspace's mark in the daemon (its dot), and the
/// next menu offers the other row.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct WorkspaceMenuReadUnreadTests {
    private static let read: ActionID = "palette.markWorkspaceRead"
    private static let unread: ActionID = "palette.markWorkspaceUnread"
    /// Classic's Toggle Unread (`KeyboardShortcutSettings.toggleUnread`): Option-Command-U.
    private static let classicKey = Shortcut("u", modifiers: [.option, .command])

    /// The visible top-level rows of the workspace row's menu, each as the action it runs.
    private static func topRows(_ services: AppServices, _ workspace: WorkspaceModel) -> [(id: ActionID?, item: NSMenuItem)] {
        let menu = services.registry.makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: workspace.id))
        return menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map { (ActionRegistry.menuRun(of: $0)?.id, $0) }
    }

    /// The row right after Pin, which must be `id`, show its title and Option-Command-U, and be the only one of the pair.
    private static func rowAfterPin(_ services: AppServices, _ workspace: WorkspaceModel, is id: ActionID,
                                    sourceLocation: SourceLocation = #_sourceLocation) throws -> NSMenuItem {
        let rows = topRows(services, workspace), ids = rows.map(\.id)
        let pin = try #require(ids.firstIndex(of: "palette.toggleWorkspacePin"), "\(ids)", sourceLocation: sourceLocation)
        try #require(ids.indices.contains(pin + 1) && ids[pin + 1] == id, "\(id) does not follow Pin: \(ids)", sourceLocation: sourceLocation)
        let other = id == read ? unread : read
        #expect(!ids.contains(other), "the row offers both \(id) and \(other): \(ids)", sourceLocation: sourceLocation)
        let item = rows[pin + 1].item
        #expect(item.title == services.registry.descriptor(for: id)?.title, sourceLocation: sourceLocation)
        #expect(item.keyEquivalent == classicKey.key && item.keyEquivalentModifierMask == classicKey.modifiers,
                "\(item.title) shows \(item.keyEquivalentModifierMask) \(item.keyEquivalent), not Option-Command-U", sourceLocation: sourceLocation)
        return item
    }

    private static func click(_ item: NSMenuItem) throws {
        let action = try #require(item.action, "\(item.title) has no action")
        NSApp.sendAction(action, to: item.target, from: item)
    }

    /// Any row can be marked unread; a row with a dot offers Mark as Read, which clears the dot.
    @Test func theRowMenuOffersMarkAsUnreadThenMarkAsRead() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            let workspace = try #require(services.daemon.store.workspaces.first)
            #expect(!workspace.showsUnreadDot, "a fresh workspace has no unread dot")
            try Self.click(try Self.rowAfterPin(services, workspace, is: Self.unread))
            try await PinnedPageTests.until({ workspace.markedUnread && workspace.showsUnreadDot },
                                            report: { "the daemon never marked \(workspace.id) unread" })

            try Self.click(try Self.rowAfterPin(services, workspace, is: Self.read))
            try await PinnedPageTests.until({ !workspace.showsUnreadDot }, report: { "Mark as Read left \(workspace.id)'s dot" })
            _ = try Self.rowAfterPin(services, workspace, is: Self.unread)
        }
    }

    /// The row's dot also shows for a tab marked unread by hand (the tab menu's Mark Tab Unread), so the row offers
    /// Mark as Read; it drops the tab's mark too, and the row offers Mark as Unread again.
    @Test func aTabMarkedUnreadMakesTheRowOfferMarkAsRead() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            let workspace = try #require(services.daemon.store.workspaces.first)
            let tab = try #require(workspace.screens.first?.panes.first?.tabs.first)
            try TabUnreadMark.set(true, tab: tab, daemon: services.daemon)
            try await PinnedPageTests.until({ tab.markedUnread }, report: { "the daemon never marked tab \(tab.id) unread" })
            #expect(!workspace.markedUnread && workspace.showsUnreadDot, "only the tab is marked, and the row shows its dot")

            try Self.click(try Self.rowAfterPin(services, workspace, is: Self.read))
            try await PinnedPageTests.until({ !tab.markedUnread && !workspace.showsUnreadDot },
                                            report: { "Mark as Read left tab \(tab.id)'s mark" })
            _ = try Self.rowAfterPin(services, workspace, is: Self.unread)
        }
    }

    /// Option-Command-U is Toggle Unread, as in classic: on a read workspace it marks the focused tab unread (the row's
    /// dot shows), and pressed again it reads the workspace (the dot goes), as the row's Mark as Read does.
    @Test func optionCommandUTogglesTheUnreadDot() async throws {
        try await AppHarnessWindows.withApp { services, _ in
            #expect(services.registry.effectiveShortcut(for: "toggleUnread") == Self.classicKey)
            try await PinnedPageTests.until({ !services.windows.registry.isLaunching }, within: .seconds(60))
            let workspace = try #require(services.windows.active?.state.workspaceID.flatMap(services.workspace(id:)),
                                         "no workspace in the active window")
            #expect(!workspace.showsUnreadDot)

            _ = services.registry.perform("toggleUnread", invocation: ActionInvocation(origin: .user))
            try await PinnedPageTests.until({ workspace.showsUnreadDot }, report: { "Toggle Unread did not mark \(workspace.id) unread" })
            _ = try Self.rowAfterPin(services, workspace, is: Self.read)

            _ = services.registry.perform("toggleUnread", invocation: ActionInvocation(origin: .user))
            try await PinnedPageTests.until({ !workspace.showsUnreadDot }, report: { "Toggle Unread did not read \(workspace.id)" })
            _ = try Self.rowAfterPin(services, workspace, is: Self.unread)
        }
    }
}
