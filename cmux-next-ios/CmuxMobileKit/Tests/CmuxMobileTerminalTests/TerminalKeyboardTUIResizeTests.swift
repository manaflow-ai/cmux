#if os(iOS) && DEBUG
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Aziz, 2026-12-04, reversing the 2026-11-15 no-resize call (Leo's "top
/// exception", #43454): "never do anything artificial like this since TUI
/// programs constantly change". The page pinned a full-screen app's first
/// rows over a bottom-pinned body while the keyboard was up, which put two
/// parts of the grid next to each other that are not next to each other in
/// the app. Now the soft keyboard gives a full-screen app (Claude Code,
/// Codex, vim) the rows above it: one real, debounced resize per settled
/// keyboard move, and the app redraws its own screen. A shell never resizes
/// for the keyboard. Covers the standalone terminal, the embedded terminal
/// and a workspace tab's page (`TerminalTabPage`, the terminal face of the
/// Chat | Terminal control too).
@MainActor
@Suite(.serialized) struct TerminalKeyboardTUIResizeTests {
    typealias Area = TerminalTUIAreaTests

    /// Longer than `TerminalResizeSettle.settle`: a size the keyboard caused
    /// has reached the session by then.
    static func pastTheSettle() async throws {
        try await Task.sleep(for: TerminalResizeSettle.settle * 2) // test: outlast the resize debounce
    }

    /// Until the session has had `count` resizes (at most 20 s): the settle's
    /// debounce runs on the main actor, which a loaded simulator runs late.
    /// The page hears the keyboard on its own center (`Area.keyboard`), so
    /// no other test's keyboard takes this one back inside the settle.
    static func untilResized(_ page: Area.Page, count: Int) async throws {
        try await TerminalPredictionInputTests.waitUntil(20) { page.session.resizes.count >= count }
    }

    /// Until the app's redraw at the new rows is on screen, its cursor drawn
    /// inside the terminal area (at most 10 s). The resize redraws the app at
    /// once, but its output reaches the surface's drawing later: on a loaded
    /// simulator a check right past the settle still saw the old grid's
    /// cursor, on row 44 under the keyboard (CI, 2026-12-15). A cursor that
    /// stays off screen still fails the check after this.
    static func untilTheCursorIsInTheArea(_ page: Area.Page) async throws {
        try await TerminalPredictionInputTests.waitUntil(10) {
            guard let view = page.screen.viewIfLoaded else { return false }
            view.layoutIfNeeded()
            let surface = page.screen.surface
            guard let clip = surface.superview?.superview?.superview, let cell = surface.visibleCursorCell else { return false }
            let area = clip.convert(clip.bounds, to: view)
            let cursor = surface.convert(cell, to: view)
            return cursor.minY >= area.minY - 0.5 && cursor.maxY <= area.maxY + 0.5
        }
    }

    /// Three keyboard show and hide rounds: each settled move sends exactly
    /// one resize, to fewer rows with the keyboard up and back to the
    /// keyboard-down rows after. `keyboardUp` checks the page with the
    /// keyboard up, past the settle.
    static func expectOneResizePerMove(_ page: Area.Page, _ state: String,
                                       keyboardUp: (Area.Page, String) throws -> Void = { _, _ in }) async throws {
        try await pastTheSettle()
        page.screen.view.setNeedsLayout()
        page.screen.view.layoutIfNeeded()
        let down = try #require(page.session.resizes.last, "\(state): the page never claimed its grid")
        for round in 0..<3 {
            let before = page.session.resizes.count
            Area.keyboard(page, height: 336)
            try await pastTheSettle()
            try await untilResized(page, count: before + 1)
            #expect(page.session.resizes.count == before + 1, "\(state), round \(round): showing the keyboard sent \(page.session.resizes.count - before) resizes, not 1. \(page.screen.debugState)")
            let up = page.session.resizes.last ?? down
            #expect(up < down, "\(state), round \(round): the keyboard did not give the app fewer rows (\(down) -> \(up)). \(page.screen.debugState)")
            try await untilTheCursorIsInTheArea(page)
            try keyboardUp(page, "\(state), round \(round), keyboard up")
            Area.keyboard(page, height: 0)
            try await pastTheSettle()
            try await untilResized(page, count: before + 2)
            #expect(page.session.resizes.count == before + 2, "\(state), round \(round): closing the keyboard sent \(page.session.resizes.count - before - 1) resizes, not 1. \(page.screen.debugState)")
            #expect(page.session.resizes.last == down, "\(state), round \(round): the keyboard-down rows are \(page.session.resizes.last ?? 0), not \(down). \(page.screen.debugState)")
        }
    }

    @Test func theKeyboardResizesAStandaloneFullScreenApp() async throws {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let page = try await Area.open(.standalone, cursorAtBottom: true)
        defer { page.close() }
        try await Self.expectOneResizePerMove(page, "standalone", keyboardUp: Area.expectContiguousSliceWithCursor)
    }

    @Test func theKeyboardResizesAnEmbeddedFullScreenApp() async throws {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let page = try await Area.open(.embedded, cursorAtBottom: true)
        defer { page.close() }
        try await Self.expectOneResizePerMove(page, "embedded", keyboardUp: Area.expectContiguousSliceWithCursor)
    }

    /// The workspace tab's page, which the Chat | Terminal control shows on
    /// its terminal face.
    @Test func theKeyboardResizesAFullScreenAppInATerminalTab() async throws {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let page = try await Area.openTab(hostGrid: false, cursorAtBottom: true)
        defer { page.close() }
        try await Self.expectOneResizePerMove(page, "tab page", keyboardUp: Area.expectContiguousSliceWithCursor)
    }

    /// vim on line 1 (the cursor in the app's first rows): the same.
    @Test func aCursorOnTheFirstRowsStaysOnScreen() async throws {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let page = try await Area.open(.standalone)
        defer { page.close() }
        try await Self.expectOneResizePerMove(page, "standalone, cursor on row 2", keyboardUp: Area.expectContiguousSliceWithCursor)
    }

    /// A keyboard shown and hidden again inside the settle sends nothing:
    /// the app is never redrawn for a size it would not keep.
    @Test func aKeyboardTakenBackInsideTheSettleSendsNothing() async throws {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let page = try await Area.open(.standalone, cursorAtBottom: true)
        defer { page.close() }
        try await Self.pastTheSettle()
        let before = page.session.resizes
        Area.keyboard(page, height: 336)
        Area.keyboard(page, height: 0)
        try await Self.pastTheSettle()
        #expect(page.session.resizes == before, "a keyboard shown and hidden at once resized the app \(before) -> \(page.session.resizes). \(page.screen.debugState)")
    }

    /// A shell (the primary screen) keeps its rows: the keyboard covers the
    /// bottom of its document, which scrolls (R1-1).
    @Test func theKeyboardNeverResizesAShell() async throws {
        await TerminalScreenTestLock.acquire()
        defer { TerminalScreenTestLock.release() }
        let page = try await Area.open(.standalone, cursorAtBottom: true)
        defer { page.close() }
        page.session.leaveTUI()
        try await TerminalPredictionInputTests.waitUntil(5) { !page.screen.model.isTUI }
        try #require(!page.screen.model.isTUI, "the app never left the alternate screen")
        try await Self.pastTheSettle()
        let before = page.session.resizes
        for round in 0..<3 {
            Area.keyboard(page, height: 336)
            try await Self.pastTheSettle()
            #expect(page.session.resizes == before, "round \(round): showing the keyboard resized a shell \(before) -> \(page.session.resizes). \(page.screen.debugState)")
            Area.keyboard(page, height: 0)
            try await Self.pastTheSettle()
            #expect(page.session.resizes == before, "round \(round): closing the keyboard resized a shell \(before) -> \(page.session.resizes). \(page.screen.debugState)")
        }
    }
}
#endif
