#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// The reader stays on what they read while the row it is in is sent again (``TranscriptSurface/splice(_:with:)``,
/// ``TranscriptSurface/replaceItem(at:with:)``).
@MainActor @Suite("The reader, their row sent again")
struct SpliceReaderTests {
    private static func reply(_ id: String, _ from: Int = 1) -> TranscriptItem {
        TranscriptItem(id: id, role: .assistant, kind: .text, string: (from..<(from + 30)).map { "Bed \(id)\($0) wants water before noon." }.joined(separator: "\n\n"))
    }

    /// The words at the view's top and where they are.
    private func top(_ view: MetalTranscriptNSView) throws -> String {
        let first = try #require(view.surface.viewport.frame().blocks.first)
        return "\(first.block.text) at \((first.y * 100).rounded() / 100)"
    }

    /// A chat's older rows come in with the row that was its first, whose gap changed: put in over the reader, that row was taken for
    /// one that kept its top, and they were at the oldest row instead.
    @Test(arguments: [0.0, 7, 400]) func olderRowsComeInOverTheirRow(offset: Double) throws {
        let view = try FindTests.view([Self.reply("a"), Self.reply("b")])
        view.surface.setOffset(offset, byReader: true)
        let before = try top(view)
        view.splice(0..<1, with: [Self.reply("x"), Self.reply("y"), Self.reply("a")])
        #expect(try top(view) == before)
    }

    /// Deep in a reply whose own row changes, over its height as yet only guessed, they stay on their paragraph; and with that row gone,
    /// on the next they saw.
    @Test func theirRowItselfChanges() throws {
        let view = try FindTests.view([Self.reply("a"), Self.reply("b"), Self.reply("c")]), document = view.surface.document
        view.surface.setOffset(document.top(of: document.firstBlock(ofItem: 1)) + 300, byReader: true)
        let before = try top(view)
        view.replaceItem(at: 1, with: Self.reply("b"))
        #expect(try top(view) == before)
        view.splice(1..<2, with: [Self.reply("b")])
        #expect(try top(view) == before)
        view.surface.setOffset(document.top(of: document.firstBlock(ofItem: 2)) - 100, byReader: true)
        _ = view.surface.viewport.frame()
        let place = document.top(of: document.firstBlock(ofItem: 2)) - view.surface.viewport.offset
        view.splice(1..<2, with: [])
        _ = view.surface.viewport.frame()
        #expect(abs(document.top(of: document.firstBlock(ofItem: 1)) - view.surface.viewport.offset - place) < 0.5)
    }

    /// One at the end stays there.
    @Test func theEndIsStillTheEnd() throws {
        let view = try FindTests.view([Self.reply("a"), Self.reply("b")]), viewport = view.surface.viewport
        view.splice(1..<2, with: [Self.reply("b"), Self.reply("c")])
        _ = viewport.frame()
        #expect(viewport.followsBottom && viewport.offset == viewport.maxOffset)
    }
}
#endif
