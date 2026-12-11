import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextOnboarding
import CmuxNextTestSupport
import Testing

/// P0 ctrlbt-real-palette: at first run the Agents window (#36372) is key and in front of Home.
/// A real Ctrl-` there ran nothing: New Terminal Tab has no menu item, and the key dispatcher
/// decided keys for main windows only. Now a keyboard-only cmux shortcut in an onboarding tool
/// window runs in the main window behind it.
@MainActor @Suite(.serialized, .closesItsWindows) struct ToolWindowKeysTests {
    /// The router holds the registry `unowned`; the suite keeps it.
    let registry: ActionRegistry
    let ran: Ran

    @MainActor final class Ran { var ids: [String] = [] }

    init() {
        let registry = ActionRegistry.standard()
        let ran = Ran()
        for descriptor in ActionCatalog.all {
            let id = descriptor.id
            registry.bind(id) { ran.ids.append(id.rawValue) }
        }
        self.registry = registry
        self.ran = ran
    }

    static func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags, keyCode: UInt16) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 1, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: keyCode))
    }

    /// The first-run Agents window, as the app makes it (not shown on screen).
    static func agentsWindow() throws -> (OnboardingWindowController, NSWindow) {
        let controller = OnboardingWindowController(model: OnboardingModel(services: MockOnboardingServices(), step: .agents), activeLook: nil)
        return (controller, try #require(controller.window))
    }

    /// The P0's own key: since #60727 New Terminal Tab (Ctrl-`) is a File menu item, so the menu's key
    /// equivalent runs it in the main window (`WindowKeyTable` runs it there for a tool window) and the
    /// router leaves the key to the menu, as it does every menu action.
    @Test func ctrlBacktickInTheAgentsWindowIsLeftToTheFileMenu() throws {
        let (controller, window) = try Self.agentsWindow()
        defer { controller.close() }
        let router = KeyRouter(registry: registry)
        let ctrlBacktick = try Self.key("`", [.control], keyCode: 50)
        #expect(registry.descriptor(for: "newSurface")?.surfaces.contains(.menu) == true, "New Terminal Tab is in File (#60727)")
        #expect(WindowKeyTable(registry: registry).behavior(for: "newSurface", in: .onboarding) == .run, "the menu runs it from the tool window")
        #expect(!router.interceptKeyDown(ctrlBacktick, in: window), "the menu takes it, not the router")
        #expect(ran.ids.isEmpty)
    }

    /// A shortcut with no menu item (Ctrl-Cmd-` Go to Last Workspace) runs in the main window behind it.
    @Test func aKeyboardOnlyShortcutInTheAgentsWindowRunsInTheMainWindow() throws {
        let (controller, window) = try Self.agentsWindow()
        defer { controller.close() }
        let router = KeyRouter(registry: registry)
        #expect(registry.descriptor(for: "workspace.selectLastUsed")?.surfaces.contains(.menu) == false)
        let ctrlCmdBacktick = try Self.key("`", [.control, .command], keyCode: 50)
        #expect(router.interceptKeyDown(ctrlCmdBacktick, in: window), "the tool window must not swallow Ctrl-Cmd-`")
        #expect(ran.ids == ["workspace.selectLastUsed"])
        #expect(router.decided.contains(ctrlCmdBacktick), "the menu must not run it again")
    }

    /// Return and Escape (the window's own keys), typing and menu actions (Cmd-W closes the tool
    /// window through the menu) stay with the window and AppKit.
    @Test func theWindowKeepsItsOwnKeysAndMenuKeys() throws {
        let (controller, window) = try Self.agentsWindow()
        defer { controller.close() }
        let router = KeyRouter(registry: registry)
        #expect(!router.interceptKeyDown(try Self.key("\r", [], keyCode: 36), in: window))
        #expect(!router.interceptKeyDown(try Self.key("a", [], keyCode: 0), in: window))
        #expect(!router.interceptKeyDown(try Self.key("w", [.command], keyCode: 13), in: window))
        #expect(ran.ids.isEmpty)
    }

    /// Only onboarding tool windows: a window no owner gave a kind is left as before.
    @Test func aKindlessWindowIsLeftAlone() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let router = KeyRouter(registry: registry)
        #expect(!router.interceptKeyDown(try Self.key("`", [.control], keyCode: 50), in: window))
        #expect(ran.ids.isEmpty)
    }
}
