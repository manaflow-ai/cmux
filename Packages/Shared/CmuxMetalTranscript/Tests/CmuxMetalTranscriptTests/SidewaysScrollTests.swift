#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A table whose words do not fit the column scrolls sideways in it, as the pane's page scrolls one
/// (`.cv-table-wrap`): c6a88ce squeezed its columns and cut its words instead (verify on c6a88ce, the 10-column table).
@MainActor @Suite("Sideways scroll")
struct SidewaysScrollTests {
    static let names = ["Watering", "Germination", "Transplanting", "Companions", "Fertilizing", "Harvesting", "Overwintering",
                        "Propagation", "Pollination", "Certification"]
    static let lines = String(repeating: "A line of prose over the table, long enough to fill the column and wrap onto a second line of it.\n\n",
                              count: 12)
    static func markdown() -> String {
        let row = { (cells: [String]) in "| " + cells.joined(separator: " | ") + " |\n" }
        return lines + row(names) + row(names.map { _ in "---" })
            + row(names.map { $0.lowercased() }.dropLast() + ["[Seedsavers](https://example.com/seeds)"]) + "\n" + lines
    }

    struct Fixture {
        let view: MetalTranscriptNSView
        let block: Int
        let box: SidewaysBox
        /// A point in the middle of the table, on screen.
        let point: CGPoint
        var viewport: TranscriptViewport { view.surface.viewport }
        @MainActor var look: SidewaysScroll.Look? { viewport.frame().blocks.first { $0.index == block }?.sideways }
    }

    static func fixture(width: CGFloat = 520) throws -> Fixture {
        let view = try CodeCardDrawTests.view(width: width, text: markdown())
        let document = view.surface.document, viewport = view.surface.viewport
        let index = try #require((0..<document.blockCount).first { document.blocks[$0].kind == .table })
        for block in 0..<document.blockCount { _ = document.laidBlock(block) }
        viewport.setOffset(document.top(of: index) - 100, byReader: true)
        _ = viewport.frame()
        let box = try #require(document.laidBlock(index).block.sideways, "the table does not scroll")
        return Fixture(view: view, block: index, box: box, point: CGPoint(x: box.rect.midX, y: 100 + box.rect.midY))
    }

    /// Every word whole, on one line each, in a box as wide as the column with the thumb's lane under it.
    @Test func aTableTooWideForItsColumnKeepsItsWords() throws {
        let fixture = try Self.fixture()
        let laid = fixture.view.surface.document.laidBlock(fixture.block).block
        let words = PaneTableTests.lines(laid)
        #expect(Self.names.allSatisfy(words.contains), "\(words)")
        #expect(fixture.box.rect.minX == 30 && fixture.box.rect.maxX == 520 - 16, "\(fixture.box.rect)")
        let text = try #require(laid.lines.map(PaneTableTests.right).max())
        #expect(text <= fixture.box.rect.minX + fixture.box.content + 0.5 && fixture.box.content > fixture.box.rect.width)
        let last = try #require(PaneTableTests.rules(laid).last)
        #expect(fixture.box.rect.maxY == last + 1 + 8)
        // One that fits has no box, so no lane.
        #expect(try PaneTableTests.table("| Bed | Notes |\n|---|---|\n| South | hose |\n", width: 520).block.sideways == nil)
    }

    /// A sideways swipe over the table moves it and nothing else, to its end and no further; one up or down moves the
    /// transcript even when it drifts sideways after.
    @Test func aSwipeScrollsTheTableAndAScrollTheTranscript() throws {
        let fixture = try Self.fixture()
        let start = fixture.viewport.offset
        fixture.view.wheel(by: CGVector(dx: -40, dy: 3), at: fixture.point, begins: true)
        fixture.view.wheel(by: CGVector(dx: -10, dy: -30), at: fixture.point, begins: false)
        #expect(fixture.look?.offset == 50 && fixture.viewport.offset == start)
        fixture.view.wheel(by: CGVector(dx: -100_000, dy: 0), at: fixture.point, begins: false)
        #expect(fixture.look?.offset == fixture.box.reach)
        fixture.view.wheel(by: CGVector(dx: 2, dy: -20), at: fixture.point, begins: true)
        fixture.view.wheel(by: CGVector(dx: 60, dy: 0), at: fixture.point, begins: false)
        #expect(fixture.look?.offset == fixture.box.reach && fixture.viewport.offset == start + 20)
    }

    /// Links, the caret and selection read the words that show under the pointer.
    @Test func thePointerReadsTheScrolledText() throws {
        let fixture = try Self.fixture()
        let laid = fixture.view.surface.document.laidBlock(fixture.block).block, text = laid.text as NSString
        let link = try #require(laid.lines.first { text.substring(with: $0.range).contains("Seedsavers") })
        fixture.view.wheel(by: CGVector(dx: -100_000, dy: 0), at: fixture.point, begins: true)
        let at = CGPoint(x: link.origin.x + 10 - fixture.box.reach, y: 100 + link.origin.y - 3)
        #expect(fixture.view.surface.link(at: at)?.absoluteString == "https://example.com/seeds")
        #expect(fixture.view.surface.word(at: at) == "Seedsavers")
        // Its place before the scroll is far past the box now, where nothing shows.
        #expect(fixture.view.surface.link(at: CGPoint(x: link.origin.x + 10, y: at.y)) == nil)
    }

    /// A drag held past the box's right edge keeps scrolling it and extends the selection.
    @Test func aDragPastTheEdgeScrollsTheTable() throws {
        let fixture = try Self.fixture()
        let line = CGPoint(x: fixture.box.rect.minX + 4, y: 100 + fixture.box.rect.minY + 20)
        fixture.view.surface.beginSelection(at: line, granularity: .character, extending: false)
        let past = CGPoint(x: fixture.box.rect.maxX + 12, y: line.y)
        for _ in 0..<600 { fixture.view.surface.autoscroll(pointer: past, frameSeconds: 1.0 / 60) }
        #expect(fixture.look?.offset == fixture.box.reach)
        #expect(fixture.view.surface.selectedText?.hasSuffix("Certification") == true, "\(fixture.view.surface.selectedText ?? "nil")")
    }

    /// Nothing of the table draws past its box, an edge fades while more lies past it, and the thumb shows while it
    /// scrolls and is gone a second after.
    @Test(arguments: [1.0, 2.0])
    func itsEdgesFadeAndItsThumbComesAndGoes(scale: Double) throws {
        let fixture = try Self.fixture()
        var now = 100.0
        fixture.viewport.sideways.clock = { now }
        func drawn() -> [QuadInstance] {
            let surface = fixture.view.surface
            surface.renderer.build(surface.viewport.frame().blocks, document: surface.document, overlay: .init(), scale: Float(scale),
                                   width: 520)
            return surface.renderer.instances.filter { $0.clip != .zero }
        }
        let left = Float(fixture.box.rect.minX * scale), right = Float(fixture.box.rect.maxX * scale)
        var quads = drawn()
        #expect(!quads.isEmpty && quads.allSatisfy { $0.clip == SIMD4(left, right, 0, 24 * Float(scale)) })
        let still = quads.count
        fixture.view.wheel(by: CGVector(dx: -60, dy: 0), at: fixture.point, begins: true)
        now += 0.5
        quads = drawn()
        #expect(quads.allSatisfy { $0.clip == SIMD4(left, right, 24 * Float(scale), 24 * Float(scale)) })
        #expect(fixture.look?.ink == 1 && fixture.viewport.sideways.isMoving)
        fixture.view.wheel(by: CGVector(dx: -100_000, dy: 0), at: fixture.point, begins: true)
        now += 2
        quads = drawn()
        #expect(quads.allSatisfy { $0.clip == SIMD4(left, right, 24 * Float(scale), 0) })
        #expect(fixture.look?.ink == 0 && !fixture.viewport.sideways.isMoving && still > 0)
    }
}
#endif
