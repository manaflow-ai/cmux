import AppKit
import Carbon.HIToolbox
import CmuxNextActions
import Testing

/// Ctrl-` opens the kind of tab the work style does not (Settings > General > Work style): with GUI, Cmd-T opens
/// the New Tab page and Ctrl-` a terminal; with Terminals, Cmd-T opens a terminal and Ctrl-` the New Tab page.
/// The key press, the menus and Settings read one value.
@MainActor @Suite struct WorkStyleCtrlBacktickTests {
    nonisolated static let ctrlBacktick = Shortcut("`", modifiers: [.control])

    private func registry(terminals: Bool) -> ActionRegistry {
        let registry = ActionRegistry.standard()
        for descriptor in ActionCatalog.all { registry.bind(descriptor.id) {} }
        registry.terminalsWorkStyle = terminals
        return registry
    }

    private func press(_ registry: ActionRegistry) throws -> String? {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0, windowNumber: 0, context: nil,
            characters: "`", charactersIgnoringModifiers: "`", isARepeat: false, keyCode: UInt16(kVK_ANSI_Grave)
        ))
        return registry.resolveShortcut(for: event)?.id.rawValue
    }

    @Test func guiKeepsCtrlBacktickOnNewTerminalTab() throws {
        let registry = registry(terminals: false)
        #expect(registry.effectiveShortcut(for: "newSurface") == Self.ctrlBacktick)
        #expect(registry.effectiveShortcut(for: "newTab.page") == nil)
        #expect(try press(registry) == "newSurface")
    }

    @Test func terminalsMovesCtrlBacktickToTheNewTabPage() throws {
        let registry = registry(terminals: true)
        #expect(registry.effectiveShortcut(for: "newSurface") == nil)
        #expect(registry.effectiveShortcut(for: "newTab.page") == Self.ctrlBacktick)
        #expect(try press(registry) == "newTab.page")
    }

    /// A change of the setting rebuilds the kept key table: the next press follows it.
    @Test func aWorkStyleChangeRebuildsTheKeys() throws {
        let registry = registry(terminals: false)
        #expect(try press(registry) == "newSurface")
        registry.terminalsWorkStyle = true
        #expect(try press(registry) == "newTab.page")
        registry.terminalsWorkStyle = false
        #expect(try press(registry) == "newSurface")
    }
}
