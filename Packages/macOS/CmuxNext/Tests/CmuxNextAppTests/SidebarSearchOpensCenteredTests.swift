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
            // A package test can run without a display. Give its host a real
            // center inside the palette's fallback desktop instead of asking
            // AppKit to center the window on a nonexistent screen.
            let size = PaletteLayout.windowSize(palette.model.experiments)
            let desktop = NSScreen.main?.visibleFrame ?? NSRect(origin: .zero, size: size)
            let width = max(960, size.width), height = max(640, size.height)
            let centerX = min(desktop.midX, desktop.maxX - size.width / 2)
            let centerY = min(desktop.midY, desktop.maxY - size.height / 2)
            window.orderFront(nil)
            window.setFrame(NSRect(x: centerX - width / 2, y: centerY - height / 2,
                                   width: width, height: height), display: false)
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
            let host = window.frame, result = panel.frame
            #expect(abs(result.midX - host.midX) <= 1, "panel \(result), host \(host), desktop \(desktop)")
            #expect(result.maxY > host.maxY - host.height / 3, "panel \(result), host \(host)")
        }
    }
}
