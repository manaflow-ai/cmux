import AppKit
import CmuxNextActions
import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

/// The command `actions` of cmux.json reach the menus the person's layout puts them in: ``ConfigActionsController``
/// registers each with the title and icon the file gives it, and its row runs the command on the target the menu
/// was opened on.
@MainActor
struct ConfigActionsMenuRowTests {
    private let own: ActionID = "cmuxConfig.run-tests"

    @Test func aCommandOfTheFileIsARowOfTheMenuItsLayoutPutsItIn() throws {
        let registry = ActionRegistry.standard()
        registry.contextMenuLayouts[.newTab] = ContextMenuLayout(items: [.item("newSurface"), .item(own.rawValue)])
        var commands: [String] = [], targets: [ActionTargetRef?] = []
        let controller = ConfigActionsController(registry: registry) { command, invocation in
            commands.append(command.command)
            targets.append(invocation.target)
        }
        let pane = ActionTargetRef(kind: .pane, id: "pane-2")
        func row() -> (menu: NSMenu, index: Int)? {
            let menu = registry.makeContextMenu(for: .newTab, target: pane)
            return menu.items.firstIndex { ActionRegistry.menuRun(of: $0)?.id == own }.map { (menu, $0) }
        }
        #expect(row() == nil, "the layout applies before the file's actions register")

        controller.apply([ConfigCommandAction(name: "run-tests", title: "Run Tests", icon: .symbol("hammer"), command: "make test")])
        let shown = try #require(row())
        #expect(shown.index == 1)
        #expect(shown.menu.items[1].title == "Run Tests")
        #expect(shown.menu.items[1].image != nil)
        shown.menu.performActionForItem(at: 1)
        #expect(commands == ["make test"])
        #expect(targets == [pane])

        // An edit of the file reaches the next menu; an action taken out of it takes its row along.
        controller.apply([ConfigCommandAction(name: "run-tests", title: "Run All Tests", command: "make test-all")])
        let edited = try #require(row())
        #expect(edited.menu.items[edited.index].title == "Run All Tests")
        #expect(edited.menu.items[edited.index].image == nil)
        controller.apply([])
        #expect(row() == nil)
    }

    /// A picture is read when its action registers, so a menu opened later draws it.
    @Test func aPictureOfTheFileIsTheRowsIcon() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "cn-own-action-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")).write(to: file)
        let registry = ActionRegistry.standard()
        registry.contextMenuLayouts[.newTab] = ContextMenuLayout(items: [.item("newSurface"), .item(own.rawValue)])
        let controller = ConfigActionsController(registry: registry) { _, _ in }
        controller.apply([ConfigCommandAction(name: "run-tests", title: "Run Tests", icon: .image(file), command: "make test")])
        func icon() -> NSImage? { registry.makeContextMenu(for: .newTab, target: nil).items[1].image }
        let end = ContinuousClock.now + .seconds(20)
        while icon() == nil, ContinuousClock.now < end { await Task.yield() }
        #expect(try #require(icon()).size == NSSize(width: 16, height: 16))
    }
}
