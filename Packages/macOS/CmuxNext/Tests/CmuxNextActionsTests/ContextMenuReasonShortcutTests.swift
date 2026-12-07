import AppKit
@testable import CmuxNextActions
import Testing

/// A right-click row that says why it is disabled draws that reason as its subtitle, which AppKit lays
/// under the shortcut column: "Close Other Tabs" drew ⌥⌘T over "Pinned tabs stay open." (Leo
/// 2026-11-07). The rule, at any depth of any menu: a row shows a reason or a shortcut, never both.
@MainActor
struct ContextMenuReasonShortcutTests {
    static let noOthers = "There are no other tabs to close. Pinned tabs stay open."

    /// Every row of `menu`, submenus included.
    private func rows(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(rows) ?? []) }
    }

    private func overlapping(_ menu: NSMenu) -> [String] {
        rows(menu).filter { item in
            if #available(macOS 14.4, *) {
                return item.subtitle != nil && !item.keyEquivalent.isEmpty
            }
            return false
        }.map(\.title)
    }

    @Test func aDisabledTabRowOmitsProseSubtitleAndKeepsItsShortcut() throws {
        let registry = ActionRegistry.standard()
        registry.bind("closeOtherTabsInPane", invoke: { _ in })
        ActionTargetReasons.set("closeOtherTabsInPane", in: registry) { _ in Self.noOthers }
        let menu = registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: "t"))
        let row = try #require(rows(menu).first { $0.identifier?.rawValue == "cmux.action.closeOtherTabsInPane" })
        #expect(row.toolTip == Self.noOthers)
        if #available(macOS 14.4, *) { #expect(row.subtitle == nil) }
        #expect(row.keyEquivalent == "t")
        #expect(row.keyEquivalentModifierMask == [.option, .command])
        #expect(overlapping(menu).isEmpty, "rows drawing a subtitle through their shortcut: \(overlapping(menu))")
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

    /// A configured disabled row keeps its tooltip and shortcut without a prose subtitle.
    @Test func aConfiguredRowWithAReasonOmitsSubtitle() throws {
        let registry = ActionRegistry.standard()
        registry.bind("closeOtherTabsInPane", invoke: { _ in })
        ActionTargetReasons.set("closeOtherTabsInPane", in: registry) { _ in Self.noOthers }
        let row = try #require(registry.makeConfiguredContextItem(for: "closeOtherTabsInPane",
                                                                  target: ActionTargetRef(kind: .tab, id: "t"), title: nil))
        #expect(row.toolTip == Self.noOthers)
        if #available(macOS 14.4, *) { #expect(row.subtitle == nil) }
        #expect(row.keyEquivalent == "t")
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

    /// #75253: every tab menu row with a binding shows it, read from the registry: the catalog's (Rename Tab ⌘R,
    /// Close Tab ⌘W, Pin Tab ⌥⌘P, Close Other Tabs ⌥⌘T) and a person's own (New Tab to the Right has none until set).
    @Test func tabMenuRowsShowTheirBindings() throws {
        let registry = ActionRegistry.standard()
        let target = ActionTargetRef(kind: .tab, id: "t")
        let bound: [(ActionID, String, NSEvent.ModifierFlags)] = [
            ("renameTab", "r", [.command]), ("closeTab", "w", [.command]), ("palette.toggleTabPin", "p", [.option, .command]),
            ("closeOtherTabsInPane", "t", [.option, .command]),
        ]
        for (id, _, _) in bound { registry.bind(id, invoke: { _ in }) }
        registry.bind("newTab.toRight", invoke: { _ in })
        let all = { (menu: NSMenu) -> [NSMenuItem] in menu.items.flatMap { [$0] + ($0.submenu?.items ?? []) } }
        let row = { (id: ActionID, menu: NSMenu) throws -> NSMenuItem in
            try #require(all(menu).first { $0.identifier?.rawValue == "cmux.action.\(id.rawValue)" }, "\(id) is not in the tab menu")
        }
        var menu = registry.makeContextMenu(for: .tab, target: target)
        for (id, key, modifiers) in bound {
            let item = try row(id, menu)
            #expect(item.keyEquivalent == key, "\(id)")
            #expect(item.keyEquivalentModifierMask == modifiers, "\(id)")
        }
        #expect(try row("newTab.toRight", menu).keyEquivalent.isEmpty)
        registry.setShortcutOverride(Shortcut("n", modifiers: [.control, .option, .command]), for: "newTab.toRight")
        menu = registry.makeContextMenu(for: .tab, target: target)
        let toRight = try row("newTab.toRight", menu)
        #expect(toRight.keyEquivalent == "n")
        #expect(toRight.keyEquivalentModifierMask == [.control, .option, .command])
    }
}
