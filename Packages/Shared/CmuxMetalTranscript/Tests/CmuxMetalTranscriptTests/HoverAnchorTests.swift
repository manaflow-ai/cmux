#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Where the links and chips are that a page's hover card stands beside: the boxes a browser has for them (webviews
/// metalRows/AppHover.tsx puts its own there), and what a host with such cards hears of the pointer.
@MainActor @Suite("Links and chips a card stands beside")
struct HoverAnchorTests {
    private static let more = String(repeating: "The rest of the paragraph goes on for long enough to take another line. ", count: 3)
    private static let site = PageSpan("how oaks drink", href: "https://example.com/oaks", chip: "web")
    private static let plan = PageSpan("the plan", href: "https://github.com/example-org/garden/pull/12", chip: "ref", icon: "github")
    private static let chat = PageSpan("Water the beds", chip: "session", press: "session:chat-beds")

    /// The items' anchors, top to bottom, as the pointer in the middle of each finds it.
    private func found(_ view: MetalTranscriptNSView) throws -> [TranscriptAnchor] {
        let viewport = view.surface.viewport
        return try viewport.frame().blocks.flatMap { visible in
            try visible.block.anchors.map { placed in
                try #require(viewport.anchor(at: CGPoint(x: placed.rect.midX, y: CGFloat(visible.y) + placed.rect.midY)))
            }
        }
    }

    /// 14 px letters are 17 tall in a line of 22.75, a wash a pixel more over and under them, and a box kept whole as tall as its line.
    /// Each one's words go on to the paragraph's end.
    @Test func eachBoxIsTheOneABrowserHasForIt() throws {
        let view = try PageReplyTests.view([.paragraph([PageSpan("Read "), Self.site, PageSpan(" and "), Self.plan, PageSpan(" by "), Self.chat, PageSpan(". " + Self.more)])])
        let anchors = try found(view), visible = try #require(view.surface.viewport.frame().blocks.first)
        #expect(anchors.map(\.pointed.link) == ["https://example.com/oaks", "https://github.com/example-org/garden/pull/12", nil])
        #expect(anchors.map(\.pointed.action) == [nil, nil, "press:session:chat-beds"])
        #expect(anchors.map(\.rect.height) == [17, 22.75, 19])
        let line = try #require(visible.block.lines.first), foot = try #require(visible.block.lines.last).bottom, top = CGFloat(visible.y)
        #expect(visible.block.lines.count > 1)
        #expect(anchors.map(\.rect.minY) == [top + line.origin.y - 14, top + line.top, top + line.origin.y - 15])
        #expect(anchors.map(\.foot) == [top + foot, top + foot, top + foot])
    }

    /// One that wraps has the box of all its lines, as `getBoundingClientRect` gives it.
    @Test func aLinkOnTwoLinesHasOneBox() throws {
        let long = PageSpan(String(repeating: "how oaks drink in a dry summer ", count: 5) + "and after", href: "https://example.com/oaks", chip: "web")
        let view = try PageReplyTests.view([.paragraph([PageSpan("Read "), long])])
        let block = try #require(view.surface.viewport.frame().blocks.first).block
        try #require(block.lines.count == 2)
        let box = try #require(block.anchors.first).rect
        #expect(block.anchors.count == 1 && box.height == 22.75 + 17)
        #expect(abs(box.minX - 30) < 0.01, "its second line starts at the column's left: \(box)")
    }

    /// A chip in a table that scrolls sideways is where its words are now, for a press too: it kept the place it had before.
    @Test func aChipGoesSidewaysWithItsTable() throws {
        let names: [PageWords] = SidewaysScrollTests.names.map { [PageSpan($0)] }
        let row: [PageWords] = names.dropLast() + [[Self.chat]]
        let view = try PageReplyTests.view([.table(PageTable(align: nil, head: names, rows: [row]))], width: 520)
        let viewport = view.surface.viewport, visible = try #require(viewport.frame().blocks.first), top = CGFloat(visible.y)
        let sideways = try #require(visible.block.sideways), chip = try #require(visible.block.anchors.first).rect.offsetBy(dx: 0, dy: top)
        try #require(chip.minX > sideways.rect.maxX, "it is past the table's edge")
        #expect(viewport.control(at: CGPoint(x: chip.midX, y: chip.midY)) == nil)
        view.wheel(by: CGVector(dx: -100_000, dy: 0), at: CGPoint(x: sideways.rect.midX, y: top + sideways.rect.midY), begins: true)
        let now = chip.offsetBy(dx: -sideways.reach, dy: 0), at = CGPoint(x: now.midX, y: now.midY)
        let ref = try #require(viewport.control(at: at)), anchor = try #require(viewport.anchor(at: at))
        #expect(view.surface.document.control(ref)?.control.action == "press:session:chat-beds")
        #expect(abs(anchor.rect.minX - now.minX) < 0.01 && anchor.rect.minY == now.minY && abs(anchor.foot - now.maxY - 8) < 0.01)
        #expect(viewport.anchor(anchor.id) == anchor)
        #expect(abs((viewport.frame(of: ref)?.midX ?? 0) - now.midX) < 0.01)
    }

    /// A file's name in a call's line has the box of its 13 px letters and a line under them while the pointer is on it, in the colour
    /// they light in, and a press there opens the call. Cut, it goes as far as what is drawn.
    @Test func aFilesNameIsUnderlinedUnderThePointer() throws {
        func open(_ name: String, width: CGFloat = 800) throws -> PaneHost {
            var read = PageLineTests.line("read", "Read \(name) · stopped") { $0.icon = "tool.read" }
            read.facts = [5..<(5 + name.utf16.count)]
            let host = try PaneHost(items: [read])
            host.view.setFrameSize(NSSize(width: width, height: 600))
            return host
        }
        let host = try open("beds.md"), surface = host.view.surface, visible = try #require(surface.viewport.frame().blocks.first)
        let anchor = try #require(try found(host.view).first), line = try #require(visible.block.lines.first)
        let before = MacAgentPanePresenter.lineWidth("Read ", MacAgentPanePresenter.system(13, bold: false))
        #expect(abs(anchor.rect.minX - line.origin.x - before) < 0.1 && anchor.rect.height == 16)
        #expect(anchor.rect.minY == CGFloat(visible.y) + line.origin.y - 13 && anchor.id.on == .words(0))
        func under(_ point: CGPoint) -> [PlacedRect] {
            surface.hover(at: point)
            surface.hoveredControl = surface.viewport.control(at: point)
            let on = TranscriptRenderer.Overlay(control: surface.hoveredControl, words: surface.hoveredWords).pointing(at: visible.index)
            return visible.block.rects.filter { $0.height1 && $0.isDrawn(pointing: on) }
        }
        let on = CGPoint(x: anchor.rect.midX, y: anchor.rect.midY), lines = under(on)
        #expect(lines.map(\.color) == [MacColor.text.index] && under(CGPoint(x: anchor.rect.minX - 8, y: on.y)).isEmpty)
        #expect(lines.first.map { $0.rect.offsetBy(dx: 0, dy: CGFloat(visible.y)) } == CGRect(x: anchor.rect.minX, y: anchor.rect.minY + 15, width: anchor.rect.width, height: 1))
        #expect(surface.viewport.control(at: on).flatMap { host.document.control($0) }?.control.action == "toggle")
        let long = try open(String(repeating: "north-", count: 40) + "bed.md", width: 480), cut = try #require(try found(long.view).first).rect
        #expect(cut.maxX <= 480 && cut.width > 200)
    }

    /// The host hears where the pointer goes on the transcript, that it left it for what shows through it, and of a press and a scroll.
    @Test func theHostHearsOfThePointer() throws {
        let host = try PaneHost(items: [TranscriptItem(id: "a", role: .assistant, kind: .text, rich: PageReply([.paragraph([PageSpan("Read "), Self.site])]).rich)])
        let view = host.view, box = try #require(try found(view).first).rect, at = CGPoint(x: box.midX.rounded(), y: box.midY.rounded())
        var heard: [TranscriptPointer] = []
        view.onPointer = { heard.append($0) }
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: view.convert(view.inView(at), to: nil), modifierFlags: [], timestamp: 0,
                                            windowNumber: host.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseMoved(with: try mouse(.mouseMoved))
        view.wheel(by: CGVector(dx: 0, dy: -10), at: at, begins: true)
        view.openings = [.init(rect: view.inView(box))]
        view.mouseMoved(with: try mouse(.mouseMoved))
        #expect(heard == [.moved(at), .scrolled, .left(at)])
    }
}

private extension PlacedRect {
    var height1: Bool { rect.height == 1 }
}
#endif
