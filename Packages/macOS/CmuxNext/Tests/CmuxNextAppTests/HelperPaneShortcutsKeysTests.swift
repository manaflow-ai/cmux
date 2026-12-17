import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextFocus
import Testing

/// A helper app in an any-content pane gets cmux's shortcuts only while the person lets it and its pane has the
/// keyboard (``KeyFacts/helperTakesShortcuts``, off by default; Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md,
/// "cmux's shortcuts"). Then Cmd-W, Cmd-T, Cmd-1 to Cmd-9 and the rest reach the app; Quit and the window's own state
/// stay cmux's, and Option-Command-Return always gives the shortcuts back before the app sees the key.
@MainActor @Suite struct HelperPaneShortcutsKeysTests {
    typealias Key = PageFirstKeysTests.Key
    typealias Helper = HelperPaneFindKeysTests

    /// Keys cmux runs first in a helper's pane today (``HelperPaneFindKeysTests/cmuxShortcutsStillRunFirst(_:)``).
    nonisolated static let shortcuts: [Key] = PageFirstKeysTests.windowKeys + PageFirstKeysTests.cmuxKeys
    /// More of cmux's keys, whatever they do in this focus: Split Right, the command palette, Settings, Close Window.
    nonisolated static let more: [Key] = [Key(name: "Cmd-D", characters: "d", keyCode: 2),
                                          Key(name: "Shift-Cmd-P", characters: "p", keyCode: 35, modifiers: [.command, .shift]),
                                          Key(name: "Cmd-,", characters: ",", keyCode: 43),
                                          Key(name: "Ctrl-Cmd-W", characters: "w", keyCode: 13, modifiers: [.command, .control])]
    nonisolated static let kept: [Key] = [Key(name: "Cmd-Q", characters: "q", keyCode: 12),
                                          Key(name: "Ctrl-Cmd-F", characters: "f", keyCode: 3, modifiers: [.command, .control])]
    nonisolated static let returnKey = Key(name: "Opt-Cmd-Return", characters: "\r", keyCode: 36, modifiers: [.command, .option])
    static let taking = KeyRouter.Facts(helperTakesShortcuts: true)

    /// A pane as the router sees one: it says whether its app takes the shortcuts, and counts what reaches it.
    final class Pane: NSView, ShortcutsTakingPane {
        var takesShortcuts = false
        var returned = false
        var returns = 0
        var keys = 0
        override var acceptsFirstResponder: Bool { true }
        func returnShortcuts() -> Bool {
            guard takesShortcuts || returned else { return false }
            if takesShortcuts { returns += 1 }
            takesShortcuts = false
            returned = true
            return true
        }
        override func keyDown(with event: NSEvent) { keys += 1 }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            keys += 1
            return true
        }
    }

    /// A window whose keyboard is in a pane (`taking`: its app has cmux's shortcuts).
    static func window(taking: Bool) -> (NSWindow, Pane) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let pane = Pane(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        pane.takesShortcuts = taking
        window.contentView?.addSubview(pane)
        window.makeFirstResponder(pane)
        return (window, pane)
    }

    // MARK: Off by default

    @Test(arguments: shortcuts) func cmuxRunsItsShortcutsUnlessThePersonSaidOtherwise(_ key: Key) throws {
        #expect(!KeyRouter.Facts().helperTakesShortcuts)
        guard case .run = try Helper.decision(key) else {
            Issue.record("\(key) went to the helper app with no word of the person's")
            return
        }
    }

    /// A pane whose app does not take them is none the router hands a key to.
    @Test func aPaneThatDoesNotTakeThemSetsNoFact() {
        let (window, _) = Self.window(taking: false)
        #expect(KeyRouter.helperTakingShortcuts(in: window) == nil)
        #expect(KeyRouter.helperTakingShortcuts(in: nil) == nil)
        window.makeFirstResponder(nil)
        #expect(KeyRouter.helperTakingShortcuts(in: window) == nil)
        window.close()
    }

    // MARK: Allowed

    @Test(arguments: shortcuts + more + Helper.findKeys) func anAllowedHelperGetsCmuxsShortcuts(_ key: Key) throws {
        #expect(try Helper.decision(key, facts: Self.taking) == .deliver, "\(key) ran a cmux action instead of reaching the helper app")
    }

    /// A store page tab names its page in the facts; the hand-over does not depend on the tab's id.
    @Test func aStoreTabOfAnAllowedHelperGetsThemToo() throws {
        var facts = Self.taking
        facts.internalPage = "remote-layer"
        #expect(try Helper.decision(Self.shortcuts[1], tab: "tab_5e1f", facts: facts) == .deliver)
    }

    /// Quit runs as it does with the hand-over off, and so does every other kept key.
    @Test(arguments: kept) func quitAndTheWindowsOwnStateStayWithCmux(_ key: Key) throws {
        #expect(try Helper.decision(key, facts: Self.taking) == Helper.decision(key), "the hand-over changed what \(key) does")
        #expect(KeyRouter.helperKeptActions == ["quit", "toggleFullScreen", "showHideAllWindows"])
        // Whatever key each kept action has, the helper pane never takes it; any other action's it does.
        let focus = Helper.focus(tab: "local-page:remote-layer:A1B2")
        for id in KeyRouter.helperKeptActions.sorted(by: { $0.rawValue < $1.rawValue }) + ["closeTab"] {
            let candidate = KeyRouter.Candidate(id: id, tier: .system, source: .registry(argument: nil))
            let kept = KeyRouter.helperKeptActions.contains(id)
            #expect(KeyRouter.helperPaneTakes(candidate, focus: focus, facts: Self.taking) == !kept, "the helper app \(kept ? "took" : "did not get") \(id)")
        }
        guard key.name == "Cmd-Q" else { return }
        guard case .run(let candidate) = try Helper.decision(key, facts: Self.taking) else {
            Issue.record("Cmd-Q went to the helper app")
            return
        }
        #expect(candidate.id == "quit")
    }

    /// The fact follows the keyboard: with it in the pane the app has them, with it anywhere else it does not.
    @Test func theFactIsThePaneWithTheKeyboard() {
        let (window, pane) = Self.window(taking: true)
        #expect(KeyRouter.helperTakingShortcuts(in: window) === pane)
        window.makeFirstResponder(nil)
        #expect(KeyRouter.helperTakingShortcuts(in: window) == nil)
        window.close()
    }

    // MARK: The way back

    @Test func optionCommandReturnGivesThemBackAndNeverReachesTheApp() throws {
        let (window, pane) = Self.window(taking: true)
        let router = KeyRouter(registry: PageFirstKeysTests.sharedRegistry)
        #expect(router.returnsHelperShortcuts(try PageFirstKeysTests.event(Self.returnKey), in: window))
        #expect(pane.returns == 1)
        #expect(pane.keys == 0)
        #expect(KeyRouter.helperTakingShortcuts(in: window) == nil)
        // A second press, or the key's repeat, is still cmux's: it never reaches the app.
        #expect(router.returnsHelperShortcuts(try PageFirstKeysTests.event(Self.returnKey), in: window))
        #expect(pane.returns == 1)
        #expect(pane.keys == 0)
        // The keypad's Enter is the same key.
        let (other, second) = Self.window(taking: true)
        let enter = Key(name: "Opt-Cmd-Enter", characters: "\u{3}", keyCode: 76, modifiers: [.command, .option])
        #expect(router.returnsHelperShortcuts(try PageFirstKeysTests.event(enter), in: other))
        #expect(second.returns == 1)
        other.close()
        window.close()
    }

    /// The whole dispatcher: the key is consumed before the chord, the binding table and the pane's view.
    @Test func theDispatcherTakesTheReturnKeyBeforeAnythingElse() throws {
        let (window, pane) = Self.window(taking: true)
        let router = KeyRouter(registry: PageFirstKeysTests.sharedRegistry)
        var traced: [String] = []
        router.trace = { traced.append($0) }
        #expect(router.interceptKeyDown(try PageFirstKeysTests.event(Self.returnKey), in: window))
        #expect(pane.returns == 1)
        #expect(pane.keys == 0)
        #expect(traced == ["helper: the shortcuts are cmux's again"])
        window.close()
    }

    @Test(arguments: shortcuts + more + kept) func noOtherKeyGivesThemBack(_ key: Key) throws {
        let (window, pane) = Self.window(taking: true)
        #expect(!KeyRouter(registry: PageFirstKeysTests.sharedRegistry).returnsHelperShortcuts(try PageFirstKeysTests.event(key), in: window))
        #expect(pane.returns == 0)
        window.close()
    }

    @Test func theReturnKeyElsewhereIsNotTaken() throws {
        let (window, pane) = Self.window(taking: false)
        #expect(!KeyRouter(registry: PageFirstKeysTests.sharedRegistry).returnsHelperShortcuts(try PageFirstKeysTests.event(Self.returnKey), in: window))
        #expect(pane.returns == 0)
        window.close()
    }
}
