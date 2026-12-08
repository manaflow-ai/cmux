import AppKit
@testable import CmuxNextFocusUI
import Foundation
import Testing

/// `CreationInputBuffer.makerRunsNow`, at the level of the hold: when a key that makes another tab of its pane
/// (Ctrl-`, Cmd-T) runs in its own turn while a hold of the window's keys is open, and when it waits in the hold as
/// before. `NewTabKeysRunInTheirOwnTurnTests` shows the same in the app on a real daemon.
///
/// The rule has two parts, and each row names one:
/// - Each creation of the hold makes a tab in a pane that stays the focused one (`open(…, staysInPane: true)`). The
///   key's pane and its tabs are there now, so the key needs no answer of the daemon. A split, a new workspace and a
///   close's read move the focus: after one of them the pane of a later key is not known until the answer comes.
/// - No key that the hold keeps now can run later as a shortcut, or as typed into what has the keyboard then: each is
///   a plain key with the lane of a creation's own terminal, and its lane takes it to that terminal whatever is made
///   meanwhile. So no act passes the act of a key that the person pressed before it.
///
/// The last rows pin what the first part rests on: with two creations in one hold, the letters typed after each New
/// Terminal key are that key's terminal's, in each order of the two answers, and a refused creation takes only its
/// own letters with it.
@MainActor @Suite struct NewTabKeyRunsNowTests {
    private static func key(_ character: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: 0, context: nil, characters: character, charactersIgnoringModifiers: character,
                                      isARepeat: false, keyCode: 0))
    }

    /// What the hold's end gives for each key: `run` (as typed, in what has the keyboard) or `type <count> into <tab>`.
    private static func ends(_ keys: [CreationInputBuffer.HeldKey]) -> [String] {
        keys.map { key in
            switch key {
            case .run: "run"
            case .type(let events, let lane, _): "type \(events.count) into \(lane.tab)"
            case .command(_, let lane, _): "command in \(lane.tab)"
            }
        }
    }

    /// A New Terminal Tab of the focused pane with its stand-in `tab`.
    private static func newTerminal(_ buffer: CreationInputBuffer, generation: UInt64, tab: String?) -> CreationInputBuffer.Ticket {
        buffer.open(generation: generation, tab: tab, machine: "local", newTerminal: true, staysInPane: true)
    }

    @Test func aHoldOfThePanesNewTerminalsLetsTheNextNewTabKeyRunNow() throws {
        let buffer = CreationInputBuffer(began: .now)
        #expect(!buffer.makerRunsNow, "a hold with no creation (a cold terminal's or a page's) let a New Tab key run now")
        _ = Self.newTerminal(buffer, generation: 7, tab: "pending_tab_1")
        #expect(buffer.makerRunsNow, "a hold of one new terminal of the pane keeps the next New Tab key")
        // Letters for the new terminal: typed while the focus names its stand-in, and typed before the focus names it.
        buffer.capture(try Self.key("l"), focusedTab: "pending_tab_1")
        buffer.capture(try Self.key("s"), focusedTab: "press", forNewestIntent: true)
        #expect(buffer.makerRunsNow, "letters held for the new terminal keep the next New Tab key")
        _ = Self.newTerminal(buffer, generation: 8, tab: "pending_tab_2")
        buffer.capture(try Self.key("x"), focusedTab: "pending_tab_2")
        #expect(buffer.makerRunsNow, "a second new terminal of the pane and its letter keep the next New Tab key")
    }

    /// The same with no stand-in (a daemon from before `terminal-placement-env-v1`): the letters typed while the create
    /// is the person's newest intent are the new terminal's.
    @Test func aNewTerminalWithNoStandInLetsTheNextNewTabKeyRunNow() throws {
        let buffer = CreationInputBuffer(began: .now)
        _ = Self.newTerminal(buffer, generation: 7, tab: nil)
        buffer.capture(try Self.key("l"), focusedTab: "press", forNewestIntent: true)
        #expect(buffer.makerRunsNow, "a letter held for a new terminal with no stand-in keeps the next New Tab key")
    }

    /// A held key that can run later as a shortcut, or as typed into what has the keyboard then, keeps its place: the
    /// next New Tab key waits behind it.
    @Test(arguments: ["a shortcut with Command", "a key with Control", "a letter typed for no creation's terminal"])
    func aHeldKeyThatCanActLaterMakesTheNextNewTabKeyWait(held: String) throws {
        let buffer = CreationInputBuffer(began: .now)
        _ = Self.newTerminal(buffer, generation: 7, tab: "pending_tab_1")
        switch held {
        case "a shortcut with Command": buffer.capture(try Self.key("k", [.command]), focusedTab: "pending_tab_1")
        case "a key with Control": buffer.capture(try Self.key("c", [.control]), focusedTab: "pending_tab_1")
        default: buffer.capture(try Self.key("l"), focusedTab: "other") // typed after the person moved to another pane
        }
        #expect(!buffer.makerRunsNow, "the hold keeps \(held), and the next New Tab key still runs now: it would act before that key")
    }

    /// A creation that moves the focused pane (a split, a new workspace, a close's read) or that does not stay in the
    /// pane (Home's dock moves the tab beside it): the next New Tab key waits, also after a later new terminal of the pane.
    @Test(arguments: ["a split", "a new workspace", "a close's read", "a new terminal that moves away"])
    func aCreationThatMovesTheFocusMakesTheNextNewTabKeyWait(first: String) throws {
        let buffer = CreationInputBuffer(began: .now)
        switch first {
        case "a split": _ = buffer.open(generation: 7, machine: "local")
        case "a new workspace": _ = buffer.open(generation: 7, machine: "local", newWorkspace: true)
        case "a close's read": _ = buffer.openClose(closing: ["tab_1"], machine: "local")
        default: _ = buffer.open(generation: 7, tab: "pending_tab_1", machine: "local", newTerminal: true)
        }
        #expect(!buffer.makerRunsNow, "a hold of \(first) lets the next New Tab key run now: its pane is not known before the answer")
        _ = Self.newTerminal(buffer, generation: 8, tab: "pending_tab_2")
        #expect(!buffer.makerRunsNow, "a hold of \(first) lets a New Tab key run now after a later new terminal of the pane")
    }

    /// A hold for a focused terminal or page that is not shown yet has no creation: its keys wait as before.
    @Test func aHoldForContentThatIsNotShownYetKeepsTheNewTabKey() {
        let terminal = CreationInputBuffer(began: .now)
        terminal.awaitSurface(of: CreationInputBuffer.HeldLane(tab: "tab_1", machine: "local"))
        #expect(!terminal.makerRunsNow, "a hold for a cold terminal lets a New Tab key run now")
        let page = CreationInputBuffer(began: .now)
        page.awaitContent(AwaitedContent(tab: "tab_2", kind: .browser), machine: "local")
        #expect(!page.makerRunsNow, "a hold for a page that is not made yet lets a New Tab key run now")
    }

    /// Ctrl-`, a, b, Ctrl-`, c, d with both creations in one hold. The focus names the first stand-in when c is typed
    /// (the second key ran in the same turn), and the second key's create is the person's newest intent: c is the
    /// second terminal's. At the end a and b go into the first terminal and c and d into the second, in each order of
    /// the two answers.
    @Test(arguments: [false, true])
    func lettersTypedAfterEachNewTerminalKeyAreThatKeysTerminals(secondAnswersFirst: Bool) throws {
        let buffer = CreationInputBuffer(began: .now)
        let first = Self.newTerminal(buffer, generation: 7, tab: "pending_tab_1")
        buffer.capture(try Self.key("a"), focusedTab: "press", forNewestIntent: true)
        buffer.capture(try Self.key("b"), focusedTab: "pending_tab_1", forNewestIntent: true)
        try #require(buffer.makerRunsNow, "setup: the second New Terminal key does not run now")
        let second = Self.newTerminal(buffer, generation: 8, tab: "pending_tab_2")
        buffer.capture(try Self.key("c"), focusedTab: "pending_tab_1", forNewestIntent: true)
        buffer.capture(try Self.key("d"), focusedTab: "pending_tab_2", forNewestIntent: true)
        let answers: [(CreationInputBuffer.Ticket, String)] = secondAnswersFirst ? [(second, "tab_9"), (first, "tab_8")] : [(first, "tab_8"), (second, "tab_9")]
        for (ticket, tab) in answers {
            #expect(!buffer.isResolved, "the hold counts as answered before the answer of \(tab)")
            buffer.resolve(ticket, awaitsFocus: true, madeTab: { tab })
        }
        #expect(buffer.isResolved, "the hold still waits after both answers")
        // The second terminal has the keyboard: its letters run as typed, and the first terminal's are typed into it.
        let ends = Self.ends(buffer.take(focused: "tab_9") { _, _ in false })
        #expect(ends == ["type 2 into tab_8", "run", "run"], "the hold's end gave \(ends) (want a and b typed into the first terminal's tab, then c and d as typed in the second)")
    }

    /// The daemon refuses the first creation and makes the second: the letters of the first go with it, into no
    /// terminal, and the letters of the second go into its terminal. Each creation stands alone.
    @Test func aRefusedCreationTakesOnlyItsOwnLetters() throws {
        let buffer = CreationInputBuffer(began: .now)
        let first = Self.newTerminal(buffer, generation: 7, tab: "pending_tab_1")
        buffer.capture(try Self.key("a"), focusedTab: "pending_tab_1")
        let second = Self.newTerminal(buffer, generation: 8, tab: "pending_tab_2")
        buffer.capture(try Self.key("c"), focusedTab: "pending_tab_2")
        buffer.capture(try Self.key("d"), focusedTab: "pending_tab_2")
        buffer.resolve(first, awaitsFocus: false)
        #expect(!buffer.isResolved, "the refusal of the first creation ended the wait for the second")
        buffer.resolve(second, awaitsFocus: true, madeTab: { "tab_9" })
        let ends = Self.ends(buffer.take(focused: "press") { _, _ in false })
        #expect(ends == ["type 2 into tab_9"], "the hold's end gave \(ends) (want only c and d, typed into the second terminal's tab)")
    }
}
