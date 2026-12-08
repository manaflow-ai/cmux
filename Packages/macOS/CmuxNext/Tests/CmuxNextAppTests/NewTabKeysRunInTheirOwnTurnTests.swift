import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// A key that makes a tab in its pane (Ctrl-`, Cmd-T), pressed fast or held down: each key makes its tab in its own
/// call. It does not wait for the daemon's answer to the key before it.
///
/// The report (2026-12-07, a session of about 1,400 workspaces): "Terminal tab creation persists a few secs after I
/// remove my fingers from spamming ctrl+`". The first key made its stand-in tab at once and opened a hold of the
/// window's keys. The hold kept each later Ctrl-` until the daemon had answered the key before it and the new terminal
/// had the keyboard, so a burst made one tab for each round trip of the daemon, and it went on after the last key.
/// The rule now: a key that makes another tab of its pane runs in its own turn while the hold waits only for terminal
/// tabs of that pane (`CreationInputBuffer.makerRunsNow`). The keys typed for each new terminal stay in the hold, each
/// for its own terminal.
///
/// The app on a fresh same-tree daemon, with the fixture and the key path of
/// `ACloseTabKeyAfterKeptNewTabKeysTests`: each key is a key-down event through the key router. The keys of one row
/// run in one turn of the main actor, so no answer of the daemon can come between them. That is harder than a person,
/// whose keys are 30 ms or more apart.
///
/// The rows:
/// - 6 keys of one kind, pressed one by one or held down (the keys after the first are repeats), for Cmd-T where it
///   makes a terminal and for Ctrl-`. In its own call each key runs its action and makes one tab. At the end there
///   are 6 new terminals in the order of the keys, no old tab is gone, no key ran a second time, and the last key's
///   tab is selected with the keyboard in its pane.
/// - Ctrl-`, three letters, Ctrl-`, three letters, in one turn. Both Ctrl-` keys run in their own call. The first
///   three letters arrive in the first new terminal and the last three in the second, and no letter arrives in the
///   other one.
/// - The same keys, then Cmd-W, in one turn. The Close Tab key closes the tab of the second Ctrl-` in its own call,
///   before the daemon answered that key, and the letters typed for that tab go with it. At the end the first new
///   terminal shows its own letters, no open terminal shows the letters of the closed tab, and no old tab is gone.
///
/// Limits:
/// - No HID event, no `nextEvent`, no event monitor: the keys start at the key router.
/// - The rows read the store's tab lists, the pane's selection, the window's first responder and the daemon's
///   screen text. They do not read pixels or times: the benchmark lane `create_burst` measures the time from each
///   key to its tab.
/// - The daemon is quiet and local. A slow daemon changes when the answers come, not what the keys do in their own
///   call: no answer comes between the keys of a row.
/// - A failure of a line that starts with `setup:` is no result.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct NewTabKeysRunInTheirOwnTurnTests {
    typealias Fixture = ACloseTabKeyAfterKeptNewTabKeysTests

    /// One burst: which key, and whether it is held down (each key after the first is a repeat).
    nonisolated struct Burst: Sendable, CustomTestStringConvertible {
        let name: String
        let characters: String
        let code: UInt16
        let command: Bool
        /// The action that the key runs.
        let action: String
        let held: Bool

        var flags: NSEvent.ModifierFlags { command ? [.command] : [.control] }
        var testDescription: String { "\(name), \(held ? "held down" : "pressed 6 times")" }

        nonisolated static let all: [Burst] = [false, true].flatMap { held in
            [Burst(name: "Cmd-T", characters: "t", code: 17, command: true, action: "newTab.default", held: held),
             Burst(name: "Ctrl-`", characters: "`", code: 50, command: false, action: "newSurface", held: held)]
        }
    }

    /// How many times an action ran.
    @MainActor private final class Runs {
        private(set) var count = 0
        func note() { count += 1 }
    }

    static let keysOfABurst = 6

    /// The new tabs (not in `start`) in the store's order.
    private static func newTabs(_ services: AppServices, since start: Set<String>) -> [TabModel] {
        PasswordManagerRouteTests.tabs(services).filter { !start.contains($0.id) }
    }

    @Test(arguments: Burst.all)
    func eachKeyOfABurstMakesItsTabInItsOwnCall(_ burst: Burst) async throws {
        try await Fixture.withTerminalPane { services, window, log in
            // Cmd-T makes a terminal: the pane's daemon holds no agent tabs.
            services.agentTabs.holdsTabs = { _ in false }
            let content = try #require(services.windows.active?.workspaceContent, "setup: the window shows no workspace")
            let pane = try #require(content.focusedPane, "setup: no pane has the focus")
            let start = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
            let keys = Fixture.Keys(services: services, window: window, log: log)
            let runs = Runs()
            services.registry.willRunObservers.append { [runs] id, _ in if id.rawValue == burst.action { runs.note() } }
            var outcomes: [Fixture.Keys.Outcome] = [], madeInOwnCall: [Int] = [], pressed: [TerminalID] = []
            var failure: (any Error)?
            do {
                // One turn of the main actor: no answer of the daemon can come between the keys.
                for index in 0..<Self.keysOfABurst {
                    let before = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
                    let key = try keys.press(burst.name, burst.characters, code: burst.code, repeats: burst.held && index > 0, flags: burst.flags)
                    let came = PasswordManagerRouteTests.tabs(services).filter { !before.contains($0.id) }
                    outcomes.append(key.outcome)
                    madeInOwnCall.append(came.count)
                    pressed += came.compactMap(\.terminalID)
                }
                try await Fixture.settle(keys, in: window, services: services)
            } catch { failure = error }

            let want = Self.keysOfABurst
            #expect(outcomes == Array(repeating: .ran, count: want),
                    "in their own calls the \(want) keys did \(outcomes) (want each key to run its action: no key waits in a hold for the answer to the key before it); \(keys.said)")
            #expect(madeInOwnCall == Array(repeating: 1, count: want),
                    "in their own calls the \(want) keys made \(madeInOwnCall) tabs (want 1 tab for each key); \(keys.said)")
            #expect(keys.keptKeysRunAgain == 0, "\(keys.keptKeysRunAgain) keys ran a second time from a hold (want 0: no key of the burst was kept); \(keys.said)")
            #expect(runs.count == want, "the action \(burst.action) ran \(runs.count) times (want \(want), one for each key); \(keys.said)")

            let new = Self.newTabs(services, since: start)
            let terminals = new.filter { $0.kind == .pty && !ProvisionalTab.isProvisional(surface: $0.surface) }
            #expect(new.count == want && terminals.count == want,
                    "at the end \(new.count) new tabs, \(terminals.count) of them terminals of the daemon (want \(want) and \(want)); \(keys.said)")
            #expect(keys.oldTabsGone.isEmpty, "at the end the old tabs \(keys.oldTabsGone) are gone (want none); \(keys.said)")
            // The order of the keys: each stand-in carries its terminal's id, and the daemon's tab carries the same id.
            let order = pane.pane.tabs.compactMap(\.terminalID).filter { pressed.contains($0) }
            #expect(pressed.count == want && order == pressed,
                    "at the end the pane lists the new terminals as \(order.map(\.rawValue)) (want the order of the keys, \(pressed.map(\.rawValue))); \(keys.said)")

            // The last key's tab is the selected one, and the keyboard is in its pane.
            if failure == nil, let last = pane.pane.tabs.first(where: { $0.terminalID != nil && $0.terminalID == pressed.last }) {
                do {
                    try await PasswordManagerRouteTests.until({
                        pane.stripModel.selectedID?.rawValue == last.id && pane.currentTabKey == last.id
                            && (window.firstResponder as? NSView)?.isDescendant(of: pane.view) == true
                    }, report: {
                        "after the burst the pane selects \(pane.stripModel.selectedID?.rawValue ?? "no tab") and shows \(pane.currentTabKey ?? "no tab") (want the last key's tab \(last.id)), and the window's first responder is \(String(describing: window.firstResponder.map { type(of: $0) })) (want a view of that pane); \(keys.said)"
                    })
                } catch { failure = error }
            }
            print("NEW-TAB-KEYS-OWN-TURN \(burst.testDescription): outcomes \(outcomes), tabs made in each own call \(madeInOwnCall), the action ran \(runs.count) times, \(keys.keptKeysRunAgain) kept keys ran again")
            if let failure { throw failure }
        }
    }

    /// One key through the key path with no modifier: a letter that the person types.
    private static func typeLetters(_ text: String, codes: [UInt16], with keys: Fixture.Keys) throws {
        for (character, code) in zip(text, codes) {
            _ = try keys.press("the letter \(character)", String(character), code: code, repeats: false, flags: [])
        }
    }

    /// Ctrl-`, "x7a", Ctrl-`, "z9b" in one turn: each Ctrl-` runs in its own call, and each word arrives in the
    /// terminal of the Ctrl-` before it, and only there.
    @Test func lettersTypedBetweenTwoNewTerminalKeysArriveInTheirOwnTerminals() async throws {
        try await Fixture.withTerminalPane { services, window, log in
            services.agentTabs.holdsTabs = { _ in false }
            let connection = try #require(services.daemon.connection, "setup: the app has no connection to its daemon")
            let start = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
            let keys = Fixture.Keys(services: services, window: window, log: log)
            var makers: [Fixture.Keys.Outcome] = [], pressed: [TerminalID] = []
            // One turn of the main actor: no answer of the daemon can come between the keys.
            for (word, codes) in [("x7a", [7, 26, 0] as [UInt16]), ("z9b", [6, 25, 11] as [UInt16])] {
                let before = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
                makers.append(try keys.press("Ctrl-`", "`", code: 50, repeats: false, flags: [.control]).outcome)
                pressed += PasswordManagerRouteTests.tabs(services).filter { !before.contains($0.id) }.compactMap(\.terminalID)
                try Self.typeLetters(word, codes: codes, with: keys)
            }
            #expect(makers == [.ran, .ran],
                    "in their own calls the two Ctrl-` keys did \(makers) (want each to run: the second does not wait behind the letters typed for the first terminal); \(keys.said)")
            try await Fixture.settle(keys, in: window, services: services)
            let new = Self.newTabs(services, since: start)
            try #require(pressed.count == 2 && new.count == 2, "the two Ctrl-` keys made \(new.count) tabs, \(pressed.count) of them in the keys' own calls (want 2 and 2); \(keys.said)")
            let first = try #require(new.first { $0.terminalID == pressed[0] }, "no tab for the first Ctrl-` key at the end; \(keys.said)")
            let second = try #require(new.first { $0.terminalID == pressed[1] }, "no tab for the second Ctrl-` key at the end; \(keys.said)")
            for (tab, own, other, name) in [(first, "x7a", "z9b", "first"), (second, "z9b", "x7a", "second")] {
                let arrived = try? await connection.request(WaitForTextRequest(surface: tab.surface, pattern: own, timeoutMs: 20_000), timeout: .seconds(25))
                let text = (try? await connection.request(ReadScreenRequest(surface: tab.surface), timeout: .seconds(5)))?.text ?? "unreadable"
                #expect(arrived?.matched == true,
                        "the letters \(own) typed after the \(name) Ctrl-` did not arrive in its terminal; its screen ends with: \(text.suffix(160)); \(keys.said)")
                #expect(!text.contains(other),
                        "the letters \(other) typed for the other new terminal arrived in the \(name) one; its screen ends with: \(text.suffix(160)); \(keys.said)")
            }
        }
    }

    /// Ctrl-`, "x7a", Ctrl-`, "z9b", Cmd-W in one turn: the Close Tab key closes the tab of the second Ctrl-` in its
    /// own call (the newest tab, whose creation the daemon has not answered), and "z9b" goes with that tab.
    @Test func aCloseTabKeyAfterTwoNewTerminalKeysClosesTheNewestWithItsLetters() async throws {
        try await Fixture.withTerminalPane { services, window, log in
            services.agentTabs.holdsTabs = { _ in false }
            let connection = try #require(services.daemon.connection, "setup: the app has no connection to its daemon")
            let start = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
            let keys = Fixture.Keys(services: services, window: window, log: log)
            var makers: [Fixture.Keys.Outcome] = [], pressed: [TerminalID] = []
            // One turn of the main actor: no answer of the daemon can come between the keys.
            for (word, codes) in [("x7a", [7, 26, 0] as [UInt16]), ("z9b", [6, 25, 11] as [UInt16])] {
                let before = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
                makers.append(try keys.press("Ctrl-`", "`", code: 50, repeats: false, flags: [.control]).outcome)
                pressed += PasswordManagerRouteTests.tabs(services).filter { !before.contains($0.id) }.compactMap(\.terminalID)
                try Self.typeLetters(word, codes: codes, with: keys)
            }
            let close = try keys.closeTab()
            let leftInOwnCall = Self.newTabs(services, since: start).compactMap(\.terminalID)
            #expect(makers == [.ran, .ran] && close == .ran,
                    "in their own calls the two Ctrl-` keys did \(makers) and the Close Tab key did \(close) (want each to run); \(keys.said)")
            #expect(pressed.count == 2 && leftInOwnCall == Array(pressed.prefix(1)),
                    "after the Close Tab key's own call the new terminals are \(leftInOwnCall.map(\.rawValue)) (want the first Ctrl-` key's only, of \(pressed.map(\.rawValue))); \(keys.said)")
            try await Fixture.settle(keys, in: window, services: services)
            let new = Self.newTabs(services, since: start)
            #expect(new.compactMap(\.terminalID) == Array(pressed.prefix(1)) && keys.oldTabsGone.isEmpty,
                    "at the end the new terminals are \(new.compactMap { $0.terminalID?.rawValue }) (want the first Ctrl-` key's only) and the old tabs \(keys.oldTabsGone) are gone (want none); \(keys.said)")
            let first = try #require(new.first { $0.terminalID == pressed.first }, "no tab for the first Ctrl-` key at the end; \(keys.said)")
            let arrived = try? await connection.request(WaitForTextRequest(surface: first.surface, pattern: "x7a", timeoutMs: 20_000), timeout: .seconds(25))
            #expect(arrived?.matched == true, "the letters x7a typed after the first Ctrl-` did not arrive in its terminal; \(keys.said)")
            for tab in PasswordManagerRouteTests.tabs(services) where tab.kind == .pty && !ProvisionalTab.isProvisional(surface: tab.surface) {
                let text = (try? await connection.request(ReadScreenRequest(surface: tab.surface), timeout: .seconds(5)))?.text ?? ""
                #expect(!text.contains("z9b"),
                        "the letters z9b typed for the closed tab arrived in the open terminal \(tab.id); its screen ends with: \(text.suffix(160)); \(keys.said)")
            }
        }
    }
}
