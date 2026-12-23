#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A right click, and when a selection rests, at the pane's event boundary. The rules are the page's, measured in Chromium
/// (verify react-menu.md).
@MainActor @Suite("Pane menu")
struct PaneMenuTests {
    private static let text = "Plan the bed by [the seed guide](https://example.com/seeds), then water it.\n\n```swift\nlet rows = 4\n```\n\nThe last bed waits."

    /// Right clicks at `point`; what its host was told, with the menu left to the host.
    private func rightClick(_ host: PaneHost, _ point: CGPoint) throws -> TranscriptPointed? {
        var told: [TranscriptPointed?] = []
        host.view.onMenu = { pointed, _ in
            told.append(pointed)
            return true
        }
        host.view.rightMouseDown(with: try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: host.view.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: host.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        #expect(told.count == 1)
        return told.first ?? nil
    }

    @Test func aRightClickSelectsTheWordOrLinkUnderIt() throws {
        let host = try PaneHost(text: Self.text), surface = host.view.surface
        let word = try rightClick(host, try host.point(host.find("water", offset: 2)))
        // The menu is that of a click on nothing selected: only one on a selection made before has its actions.
        #expect(surface.selectedText == "water" && word == TranscriptPointed(item: "a"))
        #expect(try rightClick(host, try host.point(host.find("water", offset: 2)))?.selected == "water")

        let link = try rightClick(host, try host.point(host.find("seed guide", offset: 2)))
        #expect(surface.selectedText == "the seed guide")
        #expect(link?.selected == nil && link?.link == "https://example.com/seeds")

        // On what is selected already nothing changes, however much that is.
        try host.drag(from: host.find("Plan"), to: host.end(of: "water"))
        let all = surface.selectedText
        #expect(try rightClick(host, try host.point(host.find("bed", offset: 1)))?.selected == all && surface.selectedText == all)

        // Beside the words nothing is selected any more, and a shift-click goes on from there; past the rows there is no row.
        let end = try host.end(of: "waits."), last = try host.point(end)
        let beside = try rightClick(host, CGPoint(x: last.x + 200, y: last.y))
        #expect(beside == TranscriptPointed(item: "a") && surface.selectedText == nil)
        #expect(surface.caret?.lower == end)
        #expect(try rightClick(host, CGPoint(x: 4, y: last.y)) == nil)
    }

    /// Of a file's chip it selects the word under it, and the menu is the file's.
    @Test func aRightClickOnAChipSelectsAWordOfIt() throws {
        let reply = PageReply([.paragraph(["See ", PageReplyTests.path("notes.md"), "."])])
        let host = try PaneHost(items: [TranscriptItem(id: "a", role: .assistant, kind: .text, rich: reply.rich)])
        let chip = try rightClick(host, try host.point(host.find("notes", offset: 2)))
        #expect(host.view.surface.selectedText == "notes" && chip?.action == "press:path::/garden/notes.md" && chip?.selected == nil)
    }

    /// Without a host of its own the view's menu copies, and a link's address too.
    @Test func theViewsOwnMenuFollowsTheClick() throws {
        let host = try PaneHost(text: Self.text)
        let point = try host.point(host.find("seed guide", offset: 2))
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: host.view.convert(point, to: nil), modifierFlags: [], timestamp: 0, windowNumber: host.window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let titles = try #require(host.view.menu(for: event)).items.map(\.title)
        #expect(titles.contains("Copy") && titles.contains("Copy Link") && titles.contains { $0.contains("the seed guide") })
    }

    /// Nothing stands beside a selection while it is dragged: only once the button is let go, or a key has made it.
    @Test func aSelectionRestsOnceItsDragEnds() throws {
        let host = try PaneHost(text: Self.text)
        try host.click(host.find("water", offset: 1), count: 2)
        #expect(host.view.surface.selectionRests)
        try host.press(host.point(host.find("bed")))
        #expect(!host.view.surface.selectionRests)
        try host.release(host.point(host.find("bed")))
        try host.key(124, .shift)
        #expect(host.view.surface.selectionRests && host.view.surface.selectedText == "b")
    }
}
#endif
