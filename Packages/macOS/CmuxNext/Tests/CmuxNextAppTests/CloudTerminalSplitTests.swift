@testable import CmuxNextApp
import CmuxNextDaemon
import Testing

/// Cmd-D on a Cloud terminal is one split, as a local terminal's (`remote-terminal-tab-split-v1`): the remote-terminal
/// tab is created straight in its new pane, never made in the source pane and moved, which drew the tab in that pane's
/// strip, then the split, and left the focus where it was.
struct CloudTerminalSplitTests {
    @Test(arguments: [(SplitDirection.right, false, "right"), (.down, false, "down"), (.right, true, "left"), (.down, true, "up")])
    func aPersonsSplitIsOneCreateOnTheSideTheKeyNames(_ direction: SplitDirection, _ before: Bool, _ side: String) throws {
        let split = try #require(RemoteTerminalService.atomicSplit(direction, before: before, ratio: nil, keepFocus: false, served: true))
        #expect(split.wireDirection == side)
        #expect(split.paneID.hasPrefix("pane_") && split.paneID.count == 37, "a client-minted pane id: \(split.paneID)")
    }

    @Test func aTabInThePaneIsNoSplit() {
        #expect(RemoteTerminalService.atomicSplit(nil, before: false, ratio: nil, keepFocus: false, served: true) == nil)
    }

    /// An older home daemon, and `open-remote --no-focus` or `--ratio` (which the one-commit split does not take), keep the
    /// make-then-move placement.
    @Test func whatTheOneCommitSplitCannotDoKeepsTheMove() {
        #expect(RemoteTerminalService.atomicSplit(.right, before: false, ratio: nil, keepFocus: false, served: false) == nil)
        #expect(RemoteTerminalService.atomicSplit(.right, before: false, ratio: nil, keepFocus: true, served: true) == nil)
        #expect(RemoteTerminalService.atomicSplit(.right, before: false, ratio: 0.3, keepFocus: false, served: true) == nil)
    }

    @Test func eachSplitMintsItsOwnPane() throws {
        let a = try #require(RemoteTerminalService.atomicSplit(.right, before: false, ratio: nil, keepFocus: false, served: true))
        let b = try #require(RemoteTerminalService.atomicSplit(.right, before: false, ratio: nil, keepFocus: false, served: true))
        #expect(a.paneID != b.paneID)
    }

    /// A person's Cloud terminal takes the focus where it is made, as a local one does (Cmd-D, Ctrl-` as a tab).
    @Test func aPersonsTerminalTakesTheFocusWhereItIsMade() {
        #expect(RemoteTerminalService.focusesHere(keepFocus: false, placementOwner: false))
    }

    /// A Cloud terminal whose `placed` moves it (Ctrl-` from the chat dock into a new right column, the chat header's
    /// Terminal beside the chat, a tab beside Home's dock) is focused where it lands, by that move: selecting it in the
    /// pane it was made in first drew it there, then moved it, the two steps this fix removes (a local tab's selectHere).
    @Test func aTerminalItsPlacementMovesIsNotSelectedWhereItIsMade() {
        #expect(!RemoteTerminalService.focusesHere(keepFocus: false, placementOwner: true))
        #expect(!RemoteTerminalService.focusesHere(keepFocus: true, placementOwner: false), "open-remote --no-focus")
    }
}
