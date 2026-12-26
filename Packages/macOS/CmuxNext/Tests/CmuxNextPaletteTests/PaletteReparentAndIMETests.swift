import AppKit
import CmuxNextActions
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

@MainActor
@Suite(.serialized, .closesItsWindows)
struct PaletteReparentAndIMETests {
    private static func screenOrigin() -> NSPoint {
        NSScreen.screens.first?.visibleFrame.origin ?? NSPoint(x: 100, y: 100)
    }

    @Test func reopeningOverAnotherWindowReparentsRefreshesContextAndUpdatesVisibilityCallbacks() throws {
        _ = NSApplication.shared
        let origin = Self.screenOrigin()
        let windowA = NSWindow(contentRect: NSRect(x: origin.x + 20, y: origin.y + 40, width: 640, height: 500),
                               styleMask: .titled, backing: .buffered, defer: false)
        let windowB = NSWindow(contentRect: NSRect(x: origin.x + 260, y: origin.y + 80, width: 640, height: 500),
                               styleMask: .titled, backing: .buffered, defer: false)
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false
        windowA.orderFrontRegardless()
        windowB.orderFrontRegardless()
        defer { windowA.closeAfterTest(); windowB.closeAfterTest() }

        var activeTarget = ActionTargetRef(kind: .workspace, id: "ws-a")
        var contextCaptures = 0
        var sources = PaletteSources()
        sources.context = {
            contextCaptures += 1
            return [activeTarget]
        }
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: sources, frecencyPersistence: nil)
        defer { palette.closeForTest() }

        var events: [(Bool, ObjectIdentifier?)] = []
        palette.onVisibilityChange = { open, host in
            events.append((open, host.map(ObjectIdentifier.init)))
        }

        palette.show(.commands, relativeTo: windowA)
        let panelA = try #require(palette.visiblePanel)
        let frameOverA = panelA.frame
        #expect(panelA.parent === windowA)
        #expect(contextCaptures == 1)

        // Switching pages on the same window preserves captured context.
        activeTarget = ActionTargetRef(kind: .workspace, id: "ws-b")
        palette.show(.keyboardShortcuts, relativeTo: windowA)
        #expect(contextCaptures == 1)

        // Re-opening while still visible over windowB must refresh captured context, reparent, update visibility, and move.
        palette.show(.commands, relativeTo: windowB)
        let panelB = try #require(palette.visiblePanel)
        #expect(panelB === panelA)
        #expect(panelB.parent === windowB)
        #expect(contextCaptures == 2, "reopening over another window must refresh captured targets")
        #expect(panelB.frame.origin != frameOverA.origin, "palette did not reposition over the new parent window")
        #expect(events.count == 3)
        #expect(events[0].0 == true && events[0].1 == ObjectIdentifier(windowA))
        #expect(events[1].0 == false && events[1].1 == ObjectIdentifier(windowA))
        #expect(events[2].0 == true && events[2].1 == ObjectIdentifier(windowB))
    }

    @Test func switchingFromAnchoredPageToUnanchoredModeRecentersOverParentWindow() throws {
        _ = NSApplication.shared
        let origin = Self.screenOrigin()
        let window = NSWindow(contentRect: NSRect(x: origin.x + 40, y: origin.y + 40, width: 900, height: 600),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let anchor = NSView(frame: NSRect(x: 620, y: 40, width: 240, height: 480))
        window.contentView?.addSubview(anchor)
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }

        let palette = PaletteController(registry: ActionRegistry.standard(), sources: PaletteSources(), frecencyPersistence: nil)
        defer { palette.closeForTest() }

        let anchoredPage = PalettePageSpec(id: "anchored", title: "Anchored", placeholder: "Search", providers: [])
        palette.show(page: anchoredPage, relativeTo: window, anchor: anchor)
        let anchoredFrame = try #require(palette.visiblePanel?.frame)

        palette.show(.commands, relativeTo: window)
        let centeredFrame = try #require(palette.visiblePanel?.frame)
        #expect(centeredFrame.midX < anchoredFrame.midX, "switching to an unanchored page did not recenter over the window")
    }

    @Test func hidingOrReplacingQueryDiscardsActiveIMEMarkedText() throws {
        _ = NSApplication.shared
        let origin = Self.screenOrigin()
        let window = NSWindow(contentRect: NSRect(x: origin.x + 40, y: origin.y + 40, width: 640, height: 500),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }

        let palette = PaletteController(registry: ActionRegistry.standard(), sources: PaletteSources(), frecencyPersistence: nil)
        defer { palette.closeForTest() }

        palette.show(.commands, relativeTo: window)
        let panel = try #require(palette.visiblePanel)
        let contentView = try #require(panel.contentView as? PaletteContentView)
        let searchBar = contentView.searchBar
        try #require(panel.makeFirstResponder(searchBar.field))
        let editor = try #require(searchBar.field.currentEditor() as? NSTextView)
        editor.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())

        palette.hide()
        #expect(!editor.hasMarkedText(), "hiding the palette must discard active IME marked text")

        palette.show(.commands, relativeTo: window)
        try #require(panel.makeFirstResponder(searchBar.field))
        let editor2 = try #require(searchBar.field.currentEditor() as? NSTextView)
        editor2.setMarkedText("かんじ", selectedRange: NSRange(location: 3, length: 0),
                              replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor2.hasMarkedText())

        searchBar.update(query: "reset", placeholder: "Search", chips: [], rootTitle: "Root",
                         style: .token, keywordHint: nil, isLoading: false)
        #expect(!editor2.hasMarkedText(), "programmatically replacing the query must discard active IME marked text")
        #expect(searchBar.field.stringValue == "reset")
    }
}
