import AppKit
@testable import CmuxNextActions
import Testing

/// A right-click row that says why it is disabled drew that reason as its subtitle, which AppKit lays
/// under the shortcut column: "Close Other Tabs" drew ⌥⌘T over "Pinned tabs stay open." (Leo
/// 2026-11-07). The rule, at any depth of any menu: a row draws a reason line or a shortcut, never both.
/// The tab menu draws no reason lines at all (#75253): its disabled rows keep their shortcuts.
@MainActor
struct ContextMenuReasonShortcutTests {
    static let noOthers = "There are no other tabs to close. Pinned tabs stay open."
    static let noneRight = "There are no tabs to the right to close."

    /// Every row of `menu`, submenus included.
    private func rows(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(rows) ?? []) }
    }

    private func overlapping(_ menu: NSMenu) -> [String] {
        guard #available(macOS 14.4, *) else { return [] }
        return rows(menu).filter { $0.subtitle != nil && !$0.keyEquivalent.isEmpty }.map(\.title)
    }

    private func row(_ id: ActionID, in menu: NSMenu) throws -> NSMenuItem {
        try #require(rows(menu).first { $0.identifier?.rawValue == "cmux.action.\(id.rawValue)" }, "\(id) is not in the menu")
    }

    /// #75253: Close Other Tabs and Close Tabs to the Right, disabled, draw no gray reason line; Close Other
    /// Tabs keeps ⌥⌘T, and each says why on hover. The click still does nothing (the row is disabled).
    @Test func aDisabledTabRowDrawsNoReasonLineAndKeepsItsShortcut() throws {
        let registry = ActionRegistry.standard()
        let target = ActionTargetRef(kind: .tab, id: "t")
        for (id, reason) in [("closeOtherTabsInPane", Self.noOthers), ("closeTabsToRight", Self.noneRight)] as [(ActionID, String)] {
            registry.bind(id, invoke: { _ in })
            ActionTargetReasons.set(id, in: registry) { _ in reason }
        }
        let menu = registry.makeContextMenu(for: .tab, target: target)
        let others = try row("closeOtherTabsInPane", in: menu), right = try row("closeTabsToRight", in: menu)
        if #available(macOS 14.4, *) {
            #expect(others.subtitle == nil)
            #expect(right.subtitle == nil)
        }
        #expect(others.toolTip == Self.noOthers)
        #expect(right.toolTip == Self.noneRight)
        #expect(others.keyEquivalent == "t")
        #expect(others.keyEquivalentModifierMask == [.option, .command])
        #expect(!ActionTargetReasons.canPerform("closeOtherTabsInPane", invocation: ActionInvocation(target: target), in: registry))
        #expect(overlapping(menu).isEmpty, "rows drawing a reason through their shortcut: \(overlapping(menu))")
    }

    /// Every tab menu row with a binding shows it, read from the registry: the catalog's (Rename Tab ⌘R,
    /// Close Tab ⌘W, Pin Tab ⌥⌘P) and a person's own (New Tab to the Right has none until one is set).
    @Test func tabMenuRowsShowTheirBindings() throws {
        let registry = ActionRegistry.standard()
        let target = ActionTargetRef(kind: .tab, id: "t")
        let bound: [(ActionID, String, NSEvent.ModifierFlags)] = [
            ("renameTab", "r", [.command]), ("closeTab", "w", [.command]), ("palette.toggleTabPin", "p", [.option, .command]),
            ("closeOtherTabsInPane", "t", [.option, .command]),
        ]
        for (id, _, _) in bound { registry.bind(id, invoke: { _ in }) }
        registry.bind("newTab.toRight", invoke: { _ in })
        var menu = registry.makeContextMenu(for: .tab, target: target)
        for (id, key, modifiers) in bound {
            let item = try row(id, in: menu)
            #expect(item.keyEquivalent == key, "\(id)")
            #expect(item.keyEquivalentModifierMask == modifiers, "\(id)")
        }
        #expect(try row("newTab.toRight", in: menu).keyEquivalent.isEmpty)
        registry.setShortcutOverride(Shortcut("n", modifiers: [.control, .option, .command]), for: "newTab.toRight")
        menu = registry.makeContextMenu(for: .tab, target: target)
        let toRight = try row("newTab.toRight", in: menu)
        #expect(toRight.keyEquivalent == "n")
        #expect(toRight.keyEquivalentModifierMask == [.control, .option, .command])
    }

    /// Another menu keeps its reason line, so its shortcut gives way (the pane menu's Split Right).
    @Test func aDisabledRowOfAnotherMenuShowsItsReasonWithoutItsShortcut() throws {
        let registry = ActionRegistry.standard()
        registry.bind("splitRight", invoke: { _ in })
        #expect(registry.effectiveShortcut(for: "splitRight") != nil)
        ActionTargetReasons.set("splitRight", in: registry) { _ in "The pane is too narrow." }
        let menu = registry.makeContextMenu(for: .pane, target: ActionTargetRef(kind: .pane, id: "p"))
        let item = try row("splitRight", in: menu)
        if #available(macOS 14.4, *) { #expect(item.subtitle == "The pane is too narrow.") }
        #expect(item.toolTip == "The pane is too narrow.")
        #expect(item.keyEquivalent.isEmpty)
        #expect(overlapping(menu).isEmpty, "rows drawing a reason through their shortcut: \(overlapping(menu))")
    }

    /// The same row with no reason keeps its shortcut.
    @Test func anEnabledTabRowKeepsItsShortcut() throws {
        let registry = ActionRegistry.standard()
        registry.bind("closeOtherTabsInPane", invoke: { _ in })
        let menu = registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: "t"))
        let row = try #require(rows(menu).first { $0.identifier?.rawValue == "cmux.action.closeOtherTabsInPane" })
        #expect(row.toolTip == nil)
        #expect(row.keyEquivalent == "t")
        #expect(row.keyEquivalentModifierMask == [.option, .command])
    }

    /// A configured row (a workspace group's `contextMenu`) goes through the same decoration.
    @Test func aConfiguredRowWithAReasonDropsItsShortcut() throws {
        let registry = ActionRegistry.standard()
        registry.bind("closeOtherTabsInPane", invoke: { _ in })
        ActionTargetReasons.set("closeOtherTabsInPane", in: registry) { _ in Self.noOthers }
        let row = try #require(registry.makeConfiguredContextItem(for: "closeOtherTabsInPane",
                                                                  target: ActionTargetRef(kind: .tab, id: "t"), title: nil))
        #expect(row.toolTip == Self.noOthers)
        #expect(row.keyEquivalent.isEmpty)
    }

    /// A row whose click recovers first (Sign In, then the action) shows that note, so it drops its shortcut too.
    @Test func aRecoveryNoteRowDropsItsShortcut() {
        let (registry, _, _) = ActionRecoveryTests.signedOut()
        let item = NSMenuItem(title: "Open Desktop", action: nil, keyEquivalent: "o")
        item.keyEquivalentModifierMask = [.command]
        ActionTargetTitles.decorate(item, id: ActionRecoveryTests.id, invocation: ActionInvocation(), in: registry)
        #expect(item.toolTip == "signs in first")
        #expect(item.keyEquivalent.isEmpty)
    }

    /// Bulk workspace close/archive rows stay disabled when they have nothing to act on, without
    /// adding an extra subtitle descriptor under each row (#66977).
    @Test func disabledWorkspaceBulkRowsOmitExtraDescriptors() throws {
        let registry = ActionRegistry.standard()
        let target = ActionTargetRef(kind: .workspace, id: "ws")
        let ids: [ActionID] = [
            "palette.closeOtherWorkspaces",
            "palette.closeWorkspacesBelow",
            "workspace.archiveOtherWorkspaces",
        ]
        for id in ids {
            registry.bind(id, invoke: { _ in })
            ActionTargetReasons.set(id, in: registry) { _ in "There are no workspaces." }
        }
        let menu = registry.makeContextMenu(for: .workspaceRow, target: target)
        for id in ids {
            let row = try #require(rows(menu).first { $0.identifier?.rawValue == "cmux.action.\(id.rawValue)" })
            if #available(macOS 14.4, *) { #expect(row.subtitle == nil) }
            #expect(row.toolTip == nil)
            #expect(!ActionTargetReasons.canPerform(id, invocation: ActionInvocation(target: target), in: registry))
        }
    }
}
