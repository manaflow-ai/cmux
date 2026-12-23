#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// The keyboard after a click in the transcript, as after a click in the web pane's page: it scrolls, extends the selection,
/// and gives the host every other key. Before, a click took the keyboard and every key after it went nowhere.
@MainActor @Suite("Pane keys")
struct PaneKeyTests {
    private static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126
    private static let home: UInt16 = 115, pageUp: UInt16 = 116, end: UInt16 = 119, pageDown: UInt16 = 121

    private static let long = (1...80).map { "Shelf \($0) holds one jar." }.joined(separator: "\n\n")

    /// Arrows, Page Up and Down, Home, End and Command with an arrow scroll as Chromium scrolls a page on a Mac: 40 points a
    /// line, a page less 40, and to the ends. Keys pressed while the last one still glides add up.
    @Test func keysScrollTheTranscript() throws {
        let host = try PaneHost(text: Self.long)
        let viewport = host.view.surface.viewport
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> Double {
            try host.key(code, flags)
            host.settle()
            return viewport.offset
        }
        #expect(try press(Self.home) == 0)
        #expect(!viewport.followsBottom)
        #expect(try press(Self.down) == 40)
        #expect(try press(Self.pageDown) == 600)
        #expect(try press(Self.pageUp) == 40)
        #expect(try press(Self.up) == 0)
        try host.key(Self.down)
        try host.key(Self.down)
        #expect(try press(Self.down) == 120)
        #expect(try press(Self.end) == viewport.maxOffset)
        #expect(viewport.followsBottom)
        #expect(try press(Self.up, .command) == 0)
        #expect(try press(Self.down, .command) == viewport.maxOffset)
        #expect(try press(Self.up) == viewport.maxOffset - 40)
        #expect(!viewport.followsBottom)
    }

    /// Jump to latest rides to the end and follows it from there; the reader's own scroll on the way ends the ride.
    @Test func jumpToLatestRidesToTheEnd() throws {
        let host = try PaneHost(text: Self.long)
        let viewport = host.view.surface.viewport, now = ProcessInfo.processInfo.systemUptime
        host.view.surface.setOffset(0, byReader: true)
        viewport.rideToEnd(still: false, now: now)
        #expect(viewport.isEndBound && !viewport.isAtBottom)
        #expect(viewport.offset == viewport.maxOffset - viewport.height, "a long way is ridden for its last screen")
        viewport.ride(now: now + 0.1)
        let half = viewport.offset
        #expect(half > viewport.maxOffset - viewport.height && half < viewport.maxOffset)
        host.view.surface.setOffset(half - 10, byReader: true)
        viewport.ride(now: now + 1)
        #expect(viewport.offset == half - 10 && !viewport.isEndBound)

        viewport.rideToEnd(still: false, now: now)
        viewport.ride(now: now + 1)
        #expect(viewport.isAtBottom && viewport.followsBottom)
    }

    /// Shift with an arrow extends the selection from the last click, by a character, a word (Option), a line's or the chat's
    /// end (Command); its other end stays where the click was.
    @Test func shiftAndAnArrowSelectFromTheLastClick() throws {
        let host = try PaneHost(text: "One two three\n\nFour five six\n")
        let surface = host.view.surface
        try host.click(host.end(of: "One"), count: 1)
        try host.key(Self.right, .shift)
        #expect(surface.selectedText == " ")
        try host.key(Self.right, [.shift, .option])
        #expect(surface.selectedText == " two")
        try host.key(Self.right, [.shift, .command])
        #expect(surface.selectedText == " two three")
        try host.key(Self.down, [.shift, .command])
        #expect(surface.selectedText?.hasPrefix(" two three\n") == true && surface.selectedText?.hasSuffix("Four five six") == true)
        try host.key(Self.up, [.shift, .command])
        #expect(surface.selectedText == "One")
        // Back to where it began: nothing is selected, and the next key starts there again.
        try host.key(Self.right, [.shift, .option])
        #expect(surface.selection == nil)
        try host.key(Self.left, .shift)
        #expect(surface.selectedText == "e")
    }

    /// Up and down keep to the column they began in.
    @Test func shiftAndDownKeepsItsColumn() throws {
        let host = try PaneHost(text: "Shelves hold jars\n\nNo\n\nShelves hold lamps\n")
        try host.click(host.find("hold"), count: 1)
        try host.key(Self.down, .shift)
        try host.key(Self.down, .shift)
        let focus = try #require(host.view.surface.selection?.focus)
        #expect(focus == TranscriptPosition(block: try host.find("lamps").block, index: 8))
    }

    /// A selection made with the pointer has no direction on a Mac: Shift with an arrow moves its end on that side.
    @Test func shiftAndAnArrowMoveTheNearEndOfADraggedSelection() throws {
        for back in [false, true] {
            let host = try PaneHost(text: "One two three four\n")
            let surface = host.view.surface
            let ends = (try host.find("two"), try host.end(of: "three"))
            try host.drag(from: back ? ends.1 : ends.0, to: back ? ends.0 : ends.1)
            #expect(surface.selectedText == "two three")
            try host.key(Self.left, .shift)
            #expect(surface.selectedText == " two three")
            // From now on the keys move that end.
            try host.key(Self.right, .shift)
            #expect(surface.selectedText == "two three")
        }
    }

    /// Everything else is the host's: letters, Space, Tab, Esc, and Edit > Paste, which is on only with a host that takes it.
    @Test func otherKeysAndPasteGoToTheHost() throws {
        let host = try PaneHost(text: Self.long)
        let paste = NSMenuItem(title: "", action: #selector(MetalTranscriptNSView.paste(_:)), keyEquivalent: "")
        #expect(!host.view.validateMenuItem(paste))
        var keys: [String] = [], pastes = 0
        host.view.onKey = { keys.append($0.characters ?? ""); return true }
        host.view.onPaste = { action, _ in pastes += action == #selector(NSText.paste(_:)) ? 1 : 0 }
        for (code, characters) in [(4, "h"), (49, " "), (48, "\t"), (53, "\u{1B}")] as [(UInt16, String)] {
            try host.key(code, [], characters)
        }
        try host.key(Self.down)
        try host.key(Self.right)
        #expect(keys == ["h", " ", "\t", "\u{1B}", ""], "the page's arrows scroll; a plain side arrow is the host's")
        #expect(host.view.validateMenuItem(paste))
        host.view.paste(nil)
        #expect(pastes == 1)
    }
}
#endif
