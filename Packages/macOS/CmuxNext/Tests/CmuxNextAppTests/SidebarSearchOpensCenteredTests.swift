import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

/// Exercise both surviving entry points against a window with a searchable tab.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct SidebarSearchOpensCenteredTests {
    @Test(arguments: [false, true])
    func searchAllWindowsOpensCentered(viaPalette: Bool) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            let window = try #require(services.windows.active?.window)
            let palette = services.palette, registry = services.registry
            palette.bindRegistryActions()
            window.setFrame(CGRect(x: 100, y: 100, width: 960, height: 640), display: false)
            window.center()
            window.orderFront(nil)
            try await PasswordManagerRouteTests.until({ !PasswordManagerRouteTests.tabs(services).isEmpty })
            if viaPalette {
                try #require(registry.perform("commandPalette", invocation: ActionInvocation(origin: .user)))
                await palette.model.settle()
                palette.model.send(.setQuery(GlobalSearchStrings.title))
                await palette.model.settle()
                let row = try #require(palette.model.rows.first { $0.item.actionID == "globalSearch" })
                palette.model.activate(rowID: row.id)
            } else {
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.option, .command], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "f",
                    charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3
                ))
                let action = try #require(registry.resolveShortcut(for: event)?.id)
                try #require(action == "globalSearch")
                try #require(registry.perform(action, invocation: ActionInvocation(origin: .user)))
            }
            try await PasswordManagerRouteTests.until({
                palette.model.currentPageID == GlobalSearchPage.pageID && palette.visiblePanel != nil
            }, report: { "Expected Search All Windows, got \(palette.model.currentPageID ?? "no page")" })
            let panel = try #require(palette.visiblePanel)
            #expect(abs(panel.frame.midX - window.frame.midX) <= 1)
            #expect(panel.frame.maxY > window.frame.maxY - window.frame.height / 3)
        }
    }
}
