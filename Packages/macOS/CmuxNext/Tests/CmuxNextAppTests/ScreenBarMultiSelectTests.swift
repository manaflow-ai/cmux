import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDaemon
@testable import CmuxNextTabs
import Foundation
import Testing

/// Lawrence 2026-12-05: "cmd or shift click to do bulk action on screens is broken, which is not
/// ideal. we should reuse all code from tabbar tabs, but in screens." The screen bar is a
/// `TabStripView`, but cfeffb4594f5 (#22283, Leo 2026-10-19) turned its multi-selection off
/// (`allowsMultiSelection: false`, "screen actions take one screen"), so a Cmd- or Shift-click on a
/// screen selected that one screen and every screen action took one screen. The screen bar now
/// takes the tab bar's selection (`TabMultiSelection`) and its rule for what an action acts on
/// (`TabStripModel.actingTabs`): the menu, the palette and a drag act on every selected screen.
/// Through the app against a same-tree cmux-tui daemon, as the app runs.
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ScreenBarMultiSelectTests {
    /// The window's workspace with `count` screens, its screen bar synced.
    private static func bar(with count: Int, _ services: AppServices, _ connection: DaemonConnection) async throws
        -> (content: WorkspaceContentController, bar: ScreenBarController) {
        let content = try #require(services.windows.active?.workspaceContent)
        for _ in content.workspace.screens.count..<max(count, content.workspace.screens.count) {
            _ = try await connection.newScreen(in: content.workspace.handle)
        }
        let bar = content.screenBar
        try await PinnedPageTests.until({ bar.model.tabs.count >= count && content.workspace.screens.count >= count }, within: .seconds(30),
                                        report: { "\(bar.model.tabs.count) screens in the bar" })
        return (content, bar)
    }

    /// A press on screen `index` (display order) with `modifiers`, the strip's own press path.
    private static func press(_ index: Int, _ modifiers: NSEvent.ModifierFlags, on bar: ScreenBarController) async throws {
        let id = bar.model.orderedTabs.map(\.id)[index]
        bar.view.selectOnPress(id, modifiers: modifiers)
        try await PinnedPageTests.until({ bar.model.selectedID == id || bar.model.multiSelection.contains(id) },
                                        report: { "the press on \(id) selected \(String(describing: bar.model.selectedID))" })
    }

    /// Clicks screen `first`, then Cmd-clicks each of `more`, as a person does.
    private static func select(_ first: Int, cmd more: [Int], on bar: ScreenBarController) async throws -> [StripTabID] {
        try await press(first, [], on: bar)
        for index in more { try await press(index, .command, on: bar) }
        let order = bar.model.orderedTabs.map(\.id)
        let wanted = ([first] + more).sorted().map { order[$0] }
        try await PinnedPageTests.until({ bar.model.selectedTabIDs == wanted }, report: { "selected \(bar.model.selectedTabIDs), not \(wanted)" })
        return wanted
    }

    private static func rows(_ menu: NSMenu) -> [NSMenuItem] {
        func all(_ items: [NSMenuItem]) -> [NSMenuItem] { items.flatMap { [$0] + ($0.submenu.map { all($0.items) } ?? []) } }
        return all(menu.items)
    }

    /// The screen's right-click menu, as the strip builds it on a right-click.
    private static func menu(on id: StripTabID, _ bar: ScreenBarController) throws -> NSMenu {
        try #require(bar.view.contextMenuProvider?(.tab(id, selection: bar.model.contextSelection(for: id))))
    }

    /// Runs a menu row: what `ActionMenuTarget.performAction` runs. Returns its refusal.
    private static func click(_ id: ActionID, in menu: NSMenu, _ services: AppServices) throws -> String? {
        let row = try #require(rows(menu).first { ActionRegistry.menuRun(of: $0)?.id == id }, "no \(id) row")
        let run = try #require(ActionRegistry.menuRun(of: row))
        return services.registry.capturingRefusal {
            _ = services.registry.perform(run.id, invocation: ActionInvocation(target: run.target, arguments: run.arguments))
        }
    }

    private static func title(_ id: ActionID, in menu: NSMenu) -> String? {
        rows(menu).first { ActionRegistry.menuRun(of: $0)?.id == id }?.title
    }

    @Test func cmdAndShiftClickSelectSeveralScreens() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (_, bar) = try await Self.bar(with: 4, services, connection)
            let order = bar.model.orderedTabs.map(\.id)
            try await Self.press(0, [], on: bar)
            try await Self.press(2, .command, on: bar)
            #expect(bar.model.selectedTabIDs == [order[0], order[2]], "Cmd-click selected \(bar.model.selectedTabIDs)")
            try await Self.press(3, .shift, on: bar)
            #expect(bar.model.selectedTabIDs == [order[2], order[3]], "Shift-click selected \(bar.model.selectedTabIDs)")
            try await Self.press(0, [.command, .shift], on: bar)
            #expect(bar.model.selectedTabIDs == order, "Cmd-Shift-click selected \(bar.model.selectedTabIDs)")
            // A plain press on a selected screen keeps the selection for a drag; its release (a plain click) ends it.
            if let next = bar.model.click(order[1], .plain) { bar.model.send(.select(next)) }
            try await PinnedPageTests.until({ bar.model.selectedTabIDs == [order[1]] }, report: { "a plain click keeps \(bar.model.selectedTabIDs)" })
        }
    }

    @Test func theMenuClosesEverySelectedScreen() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (content, bar) = try await Self.bar(with: 4, services, connection)
            let ids = try await Self.select(1, cmd: [3], on: bar)
            let menu = try Self.menu(on: ids[1], bar)
            #expect(Self.title("screen.close", in: menu) == "Close Screens",
                    "the row does not say it closes the selected screens")
            let refusal = try Self.click("screen.close", in: menu, services)
            #expect(refusal == nil, "Close Screens refused: \(refusal ?? "")")
            let closed = Set(ids.map(\.rawValue))
            try await PinnedPageTests.until({ !content.workspace.screens.contains { closed.contains($0.id) } },
                                            report: { "open: \(content.workspace.screens.map(\.id))" })
            #expect(content.workspace.screens.count == 2, "an unselected screen closed: \(content.workspace.screens.count) left")
        }
    }

    @Test func theMenuPinsAndColorsEverySelectedScreen() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (content, bar) = try await Self.bar(with: 3, services, connection)
            let ids = try await Self.select(1, cmd: [2], on: bar)
            let selected = Set(ids.map(\.rawValue))
            let screens = { content.workspace.screens.filter { selected.contains($0.id) } }
            let color = try Self.click("screen.color.blue", in: Self.menu(on: ids[0], bar), services)
            #expect(color == nil, "Blue refused: \(color ?? "")")
            try await PinnedPageTests.until({ screens().allSatisfy { $0.color == "blue" } }, report: { "colors \(screens().map(\.color))" })
            #expect(content.workspace.screens.first { !selected.contains($0.id) }?.color == nil, "an unselected screen took the color")
            let menu = try Self.menu(on: ids[0], bar)
            #expect(Self.title("screen.togglePin", in: menu) == "Pin Screens")
            let pin = try Self.click("screen.togglePin", in: menu, services)
            #expect(pin == nil, "Pin Screens refused: \(pin ?? "")")
            try await PinnedPageTests.until({ screens().allSatisfy(\.pinned) }, report: { "pinned \(screens().map(\.pinned))" })
            #expect(content.workspace.screens.filter(\.pinned).count == 2, "an unselected screen was pinned")
        }
    }

    /// The palette runs a screen action with no target: the focused screen with the rest of the
    /// bar's selection, as the tab palette does (`AppActionContext.actingTabs`).
    @Test func thePaletteActsOnTheSameSelectedScreens() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (content, bar) = try await Self.bar(with: 3, services, connection)
            let ids = try await Self.select(0, cmd: [2], on: bar)
            #expect(services.registry.action(for: "screen.close")?.paletteTitle?() == "Close Screens")
            let refusal = services.registry.capturingRefusal { _ = services.registry.perform("screen.close", invocation: ActionInvocation()) }
            #expect(refusal == nil, "the palette's Close Screens refused: \(refusal ?? "")")
            let closed = Set(ids.map(\.rawValue))
            try await PinnedPageTests.until({ !content.workspace.screens.contains { closed.contains($0.id) } },
                                            report: { "open: \(content.workspace.screens.map(\.id))" })
            #expect(content.workspace.screens.count == 1)
        }
    }

    @Test func theMenuMovesEverySelectedScreenToOneNewWorkspace() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (content, bar) = try await Self.bar(with: 4, services, connection)
            let ids = try await Self.select(1, cmd: [2], on: bar)
            let source = content.workspace
            let moved = Set(ids.map(\.rawValue))
            let refusal = try Self.click("screen.moveToNewWorkspace", in: Self.menu(on: ids[0], bar), services)
            #expect(refusal == nil, "Move Screens to New Workspace refused: \(refusal ?? "")")
            let store = services.daemon.store
            let target = { store.workspaces.first { $0 !== source && $0.screens.contains { moved.contains($0.id) } } }
            try await PinnedPageTests.until({ target()?.screens.filter { moved.contains($0.id) }.count == 2 }, within: .seconds(30),
                                            report: { "moved into \(store.workspaces.filter { $0.screens.contains { moved.contains($0.id) } }.map(\.name))" })
            #expect(!source.screens.contains { moved.contains($0.id) }, "a selected screen stayed")
            #expect(source.screens.count == 2, "an unselected screen moved")
        }
    }

    /// A drag of one of several selected screens drops them all in order (the strip sends
    /// `.reorderTabs`, as for tabs); the bar's order and the daemon's agree after it.
    @Test func aDragMovesEverySelectedScreen() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (content, bar) = try await Self.bar(with: 4, services, connection)
            let ids = try await Self.select(0, cmd: [1], on: bar)
            let order = bar.model.orderedTabs.map(\.id)
            let target = bar.model.orderMovingSelection(to: 2)
            #expect(target == [order[2], order[3], order[0], order[1]])
            bar.model.send(.reorderTabs(target))
            try await PinnedPageTests.until({ content.workspace.screens.map(\.id) == target.map(\.rawValue) },
                                            report: { "daemon order \(content.workspace.screens.map(\.id)), wanted \(target)" })
            try await PinnedPageTests.until({ bar.model.orderedTabs.map(\.id) == target })
            #expect(Set(bar.model.selectedTabIDs) == Set(ids), "the drop dropped the selection")
        }
    }
}
