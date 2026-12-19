import AppKit
import Carbon.HIToolbox
@testable import CmuxNextDesign
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import GhosttyNextKit
import Testing

/// Copy mode (⇧⌘M) on a real Ghostty surface fed real output. A person scrolled back in the
/// scrollback pressed ⇧⌘M and got "Ghostty rejected keyboard_copy_cursor_set": entering
/// scrolled to the bottom (`scroll_to_bottom`, which Ghostty runs later on its IO thread) and
/// read the cursor back at once, so it was still off screen and copy mode refused.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalCopyModeScrolledBackTests {
    final class Harness {
        let io = ScriptedTerminalIO()
        let session: TerminalSession
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 480, height: 240), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        /// The scroll keys keep the cursor on screen from Ghostty's scrollbar update, which comes
        /// from the renderer: the window draws while the runner's window server occludes it.
        let drew = WindowDrawPolicy.drawsWhenOccluded

        @MainActor init() throws {
            _ = NSApplication.shared
            _ = GhosttyRuntime.shared
            WindowDrawPolicy.drawsWhenOccluded = true
            session = TerminalSession(io: io)
            try #require(session.surfaceView.surface != nil, "libghostty created no surface")
            window.isReleasedWhenClosed = false
            window.contentView = session.view
            window.orderFrontRegardless()
            session.view.layoutSubtreeIfNeeded()
            try #require(window.makeFirstResponder(session.surfaceView))
        }

        @MainActor func close() {
            session.surfaceView.toggleCopyModeOff()
            io.finish()
            window.close()
            WindowDrawPolicy.drawsWhenOccluded = drew
        }

        var view: TerminalSurfaceView { session.surfaceView }

        @MainActor var metrics: ghostty_surface_grid_metrics_s? {
            guard let surface = view.surface else { return nil }
            var metrics = ghostty_surface_grid_metrics_s()
            return ghostty_surface_grid_metrics(surface, &metrics) ? metrics : nil
        }

        /// The copy cursor: the selection's moving end.
        @MainActor var cursor: ghostty_surface_selection_end_s? {
            guard let surface = view.surface else { return nil }
            var end = ghostty_surface_selection_end_s()
            return ghostty_surface_selection_end(surface, &end) ? end : nil
        }

        @MainActor func wait(_ done: @MainActor () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while ContinuousClock.now < deadline, !done() {
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        /// One key press as AppKit delivers it to the focused terminal.
        @MainActor func press(_ character: String, keyCode: Int, modifiers: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: character,
                                             charactersIgnoringModifiers: character, isARepeat: false,
                                             keyCode: UInt16(keyCode))!
                if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
            }
        }
    }

    @Test func copyModeStartsWhereThePersonScrolledBackAndItsCursorMoves() async throws {
        let h = try Harness()
        defer { h.close() }
        let lines = (1...200).map { "line \($0)" }.joined(separator: "\r\n")
        h.io.send(.output(Data(lines.utf8)))
        try await h.wait { h.metrics.map { $0.cursor_in_viewport && $0.cursor_row > 0 && $0.cursor_row == $0.rows - 1 } ?? false }
        let rows = try #require(h.metrics?.rows)

        // Scrolled back: the shell's cursor is below the screen.
        _ = h.view.performBindingAction(.scrollToTop)
        try await h.wait { h.metrics.map { !$0.cursor_in_viewport } ?? false }
        try #require(h.metrics.map { !$0.cursor_in_viewport } == true, "scroll_to_top left the cursor on screen")

        #expect(h.view.toggleCopyMode(), "copy mode refused while scrolled back")
        #expect(h.view.isCopyModeActive)
        // It starts on the bottom visible row and leaves the view where the person scrolled.
        let start = try #require(h.cursor, "copy mode placed no cursor")
        #expect(start.in_viewport && start.row == Int32(rows) - 1 && start.column == 0)
        #expect(h.metrics?.cursor_in_viewport == false, "entering copy mode scrolled the view")

        // k moves the cursor up a row.
        h.press("k", keyCode: kVK_ANSI_K)
        let moved = try #require(h.cursor)
        #expect(moved.row == start.row - 1 && moved.in_viewport)
    }

    /// Ctrl-B scrolls a page back. Ghostty scrolls later, on its IO thread, so the cursor that
    /// had to stay on screen was clamped against the old viewport: it was left off screen, and
    /// the next k scrolled the view back to it.
    @Test func aScrollKeyKeepsTheCursorOnScreenAndKMovesItThere() async throws {
        let h = try Harness()
        defer { h.close() }
        let lines = (1...200).map { "line \($0)" }.joined(separator: "\r\n")
        h.io.send(.output(Data(lines.utf8)))
        try await h.wait { h.metrics.map { $0.cursor_in_viewport && $0.cursor_row > 0 && $0.cursor_row == $0.rows - 1 } ?? false }
        let rows = try #require(h.metrics?.rows)
        #expect(h.view.toggleCopyMode())

        h.press("\u{02}", keyCode: kVK_ANSI_B, modifiers: .control)
        try await h.wait { h.metrics.map { !$0.cursor_in_viewport } ?? false && h.cursor?.in_viewport == true }
        #expect(h.metrics?.cursor_in_viewport == false, "Ctrl-B did not scroll back")
        let clamped = try #require(h.cursor)
        #expect(clamped.in_viewport && clamped.row == Int32(rows) - 1, "the cursor was left off screen")

        h.press("k", keyCode: kVK_ANSI_K)
        #expect(h.cursor?.row == clamped.row - 1)
        #expect(h.metrics?.cursor_in_viewport == false, "k scrolled the view back to the bottom")
    }

    @Test func copyModeStartsOnTheShellsCursorWhenItIsOnScreen() async throws {
        let h = try Harness()
        defer { h.close() }
        h.io.send(.output(Data("one\r\ntwo\r\n$ ".utf8)))
        try await h.wait { h.metrics.map { $0.cursor_in_viewport && $0.cursor_row == 2 } ?? false }

        #expect(h.view.toggleCopyMode())
        let start = try #require(h.cursor)
        #expect(start.row == 2 && start.column == 2)
        h.press("k", keyCode: kVK_ANSI_K)
        #expect(h.cursor?.row == 1)
    }
}

private extension TerminalSurfaceView {
    func toggleCopyModeOff() {
        if isCopyModeActive { toggleCopyMode() }
    }
}
