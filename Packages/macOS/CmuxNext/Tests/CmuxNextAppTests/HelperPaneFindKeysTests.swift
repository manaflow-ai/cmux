import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextFocus
import Testing

/// An any-content pane (a helper app's window, Packages/Shared/CmuxRemoteLayerKit) owns Find and its neighbors as a
/// web page may (``KeyRouter/pageOwnableActions``): Cmd-F reaches the app's own search. cmux's Find refused there
/// ("not a terminal") and the app never saw the key: a Markdown editor's Cmd-F search (the pane app campaign,
/// 14-markdown) did nothing. Every other cmux shortcut still runs first, as over a web page.
@MainActor @Suite struct HelperPaneFindKeysTests {
    typealias Key = PageFirstKeysTests.Key

    nonisolated static let findKeys: [Key] = PageFirstKeysTests.pageOwnedKeys + [Key(name: "Cmd-E", characters: "e", keyCode: 14)]

    static func focus(tab: String) -> FocusState {
        var focus = FocusState()
        focus.resolved = .page(pane: "pane_helper", tab: tab)
        return focus
    }

    static func decision(_ key: Key, tab: String = "local-page:remote-layer:A1B2", facts: KeyRouter.Facts = .init()) throws -> KeyRouter.Decision {
        KeyRouter(registry: PageFirstKeysTests.sharedRegistry).decide(try PageFirstKeysTests.event(key), focus: focus(tab: tab),
                                                                      keyWindow: .content, facts: facts)
    }

    @Test(arguments: findKeys) func findKeysReachTheHelper(_ key: Key) throws {
        #expect(try Self.decision(key) == .deliver, "\(key) ran a cmux action instead of reaching the helper app")
    }

    /// A store page tab (`page-tabs-v1`) names its page in the facts, not in its id.
    @Test func aStoreTabOfAHelperGetsFindToo() throws {
        let decision = try Self.decision(Self.findKeys[0], tab: "tab_5e1f", facts: KeyRouter.Facts(internalPage: "remote-layer"))
        #expect(decision == .deliver)
    }

    @Test(arguments: PageFirstKeysTests.windowKeys + PageFirstKeysTests.cmuxKeys) func cmuxShortcutsStillRunFirst(_ key: Key) throws {
        guard case .run = try Self.decision(key) else {
            Issue.record("\(key) went to the helper app before cmux ran its action")
            return
        }
    }

    /// A helper app as the left sidebar (`cmux helper sidebar set`) is the window's sidebar: with the keyboard in it,
    /// cmux still switches workspaces (Cmd-1 to Cmd-9) and tabs, and a plain key is the helper's.
    @Test(arguments: PageFirstKeysTests.windowKeys) func aSidebarHelperNeverTakesAWorkspaceShortcut(_ key: Key) throws {
        guard case .run = try Self.sidebarDecision(key) else {
            Issue.record("\(key) went to the sidebar's helper app before cmux ran its action")
            return
        }
    }

    @Test func aSidebarHelperGetsItsArrowKeys() throws {
        #expect(try Self.sidebarDecision(Key(name: "Down", characters: "\u{F701}", keyCode: 125, modifiers: [])) == .deliver)
    }

    private static func sidebarDecision(_ key: Key) throws -> KeyRouter.Decision {
        var focus = FocusState()
        focus.resolved = .sidebar(keyboard: true)
        return KeyRouter(registry: PageFirstKeysTests.sharedRegistry).decide(try PageFirstKeysTests.event(key), focus: focus, keyWindow: .content, facts: .init())
    }

    /// Another internal page keeps cmux's Find (its own search field, or a refusal).
    @Test func anotherPageKeepsCmuxFind() throws {
        guard case .run(let candidate) = try Self.decision(Self.findKeys[0], tab: "local-page:files-pane:A1B2") else {
            Issue.record("Cmd-F did not run cmux Find on another internal page")
            return
        }
        #expect(candidate.id == "find")
    }
}
