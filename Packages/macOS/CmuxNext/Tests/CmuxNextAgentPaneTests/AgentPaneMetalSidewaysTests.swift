import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CmuxNextDesign
import Testing

/// Which sideways swipes over the Metal transcript stay in the chat: the layout's column strip asks the view under the
/// pointer first (`LayoutRootView+ScrollClaim.swift`), and with no answer it would slide the columns while the reader
/// swiped a wide table.
@MainActor @Suite("Metal transcript sideways swipe")
struct AgentPaneMetalSidewaysTests {
    @Test func aSwipeOverAWideTableIsTheChatsAndElsewhereTheColumns() throws {
        let names = ["Watering", "Germination", "Transplanting", "Companions", "Fertilizing", "Overwintering", "Propagation"]
        let row = { (cells: [String]) in "| " + cells.joined(separator: " | ") + " |\n" }
        let text = "A line of prose.\n\n" + row(names) + row(names.map { _ in "---" }) + row(names) + "\n"
            + "| Bed | Tap |\n|---|---|\n| South | hose |\n"
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 420, height: 600))
        view.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array(text.utf8))])
        let viewport = view.surface.viewport, document = view.surface.document
        viewport.setOffset(0, byReader: true)
        _ = viewport.frame()
        let claiming = try #require((view as NSView) as? any HorizontalScrollClaiming)
        let tables = (0..<document.blockCount).filter { document.blocks[$0].kind == .table }
        try #require(tables.count == 2)
        func middle(_ block: Int) -> NSPoint {
            NSPoint(x: 200, y: document.top(of: block) + Double(document.laidBlock(block).block.height) / 2 - viewport.offset)
        }
        #expect(claiming.claimsHorizontalScroll(at: middle(tables[0])))
        #expect(!claiming.claimsHorizontalScroll(at: middle(0)) && !claiming.claimsHorizontalScroll(at: middle(tables[1])))
        #expect(!claiming.claimsHorizontalScroll(at: NSPoint(x: 200, y: 4000)))
    }
}
