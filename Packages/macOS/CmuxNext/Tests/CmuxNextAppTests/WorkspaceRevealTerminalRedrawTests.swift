import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextTestSupport
@testable import CmuxNextTerminal
import Testing

/// ask-c98cbfb7bb (Leo 2026-11-29): "i leave a tab then resize another tab and then i go back and then it re-renders
/// instead of simply already being at hte new position". A real terminal is a page its workspace's first frame waits
/// for (`WorkspaceFirstFrame`, `DrawnPages`) once it drew, and a hide never leaves that wait hanging.
@MainActor
@Suite(.closesItsWindows)
struct WorkspaceRevealTerminalRedrawTests {
    typealias Harness = SplitTerminalResizeCountTests

    @Test func aTerminalThatDrewIsAPageTheRevealWaitsFor() async throws {
        _ = NSApplication.shared
        let screen = Harness.Screen(Harness.pair)
        defer { screen.close() }
        try screen.attachTerminal("p1")
        await screen.drain()
        let surface = try #require(screen.terminals["p1"]?.session.surfaceView)
        #expect(surface.hasDrawnFrame, "a terminal sized while shown drew a frame of its own")
        let found = DrawnPages(in: screen.root).pages.contains { $0 === surface }
        #expect(found, "the workspace's first frame counts its terminal")
    }

    @Test func aTerminalAtItsSizeAnswersOnceTheRevealsLayoutIsDone() async throws {
        _ = NSApplication.shared
        let screen = Harness.Screen(Harness.pair)
        defer { screen.close() }
        try screen.attachTerminal("p1")
        await screen.drain()
        let surface = try #require(screen.terminals["p1"]?.session.surfaceView)
        var answered = 0
        surface.whenRedrawn { answered += 1 }
        #expect(answered == 0, "asked before the reveal's layout: it answers after it")
        surface.revealLayoutDone()
        #expect(answered == 1, "no new size waits for its frame: it answers at once")
    }

    @Test func aHiddenTerminalHoldsNoReveal() async throws {
        _ = NSApplication.shared
        let screen = Harness.Screen(Harness.pair)
        defer { screen.close() }
        try screen.attachTerminal("p1")
        await screen.drain()
        let surface = try #require(screen.terminals["p1"]?.session.surfaceView)
        screen.root.isHidden = true
        var answered = 0
        surface.whenRedrawn { answered += 1 }
        surface.revealLayoutDone()
        #expect(answered == 1, "a terminal not shown has no frame to wait for")
    }
}
