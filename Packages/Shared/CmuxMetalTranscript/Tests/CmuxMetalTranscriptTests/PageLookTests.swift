#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import CoreText
import Testing

/// The transcript in the code font and the column its page has (``MacPageLook``): the terminal's font and Chat Text Width. Up to
/// 65217beb code was always Menlo and the column always 800, whatever the settings said.
@MainActor @Suite("The page's look")
struct PageLookTests {
    static let words = "Rake `oak` beds.\n\n```swift\nlet beds = 12\n```\n"

    /// The font families of the text of the block that says `words`: a card's label is not of it.
    static func families(_ document: TranscriptDocument, _ words: String) throws -> Set<String> {
        let block = try #require((0..<document.blockCount).first { document.displayText($0).contains(words) })
        let runs = document.laidBlock(block).block.lines.flatMap { (CTLineGetGlyphRuns($0.line) as? [CTRun]) ?? [] }
        return Set(runs.compactMap { runFont(CTRunGetAttributes($0) as NSDictionary) }.map { CTFontCopyFamilyName($0) as String })
    }

    /// Code is drawn in the first of the page's families there is, in a line of text and in a card, as wide as that font sets it; the
    /// words around it keep the interface's.
    @Test func codeIsInThePagesFont() throws {
        let host = try PaneHost(text: Self.words), document = host.document
        let presenter = try #require(document.presenter as? MacAgentPanePresenter)
        let prose = try Self.families(document, "Rake").subtracting(["Menlo"])
        #expect(try Self.families(document, "let beds") == ["Menlo"])
        #expect(try Self.families(document, "Rake").contains("Menlo"))

        let look = MacPageLook(plain: true, mono: ["No Such Family", "Courier New", "Menlo", "monospace"])
        let first = presenter.setLook(look), again = presenter.setLook(look)
        #expect(first && !again)
        host.view.surface.viewport.relayout()
        #expect(try Self.families(document, "let beds") == ["Courier New"])
        #expect(try Self.families(document, "Rake") == prose.union(["Courier New"]))
        // Courier New's characters are 0.6 em, Menlo's 0.602.
        #expect(abs(presenter.codeAdvance - 7.2) < 0.005, "\(presenter.codeAdvance)")
        for font in [presenter.faces.prose.code, presenter.faces.table.code, presenter.pieceFaces.text, presenter.keyFont] {
            #expect(CTFontCopyFamilyName(font) as String == "Courier New")
        }

        presenter.setLook(MacPageLook(plain: true))
        host.view.surface.viewport.relayout()
        #expect(try Self.families(document, "let beds") == ["Menlo"])
    }

    /// The column in a pane 1200 wide: as wide as the page's setting has it, and all of the pane but its edges in Full Width.
    @Test(arguments: [(nil, 200, 1000), (960, 120, 1080), (640, 280, 920), (0, 16, 1184)] as [(Double?, CGFloat, CGFloat)])
    func theColumnIsThePages(most: Double?, left: CGFloat, right: CGFloat) {
        let presenter = MacAgentPanePresenter()
        presenter.setLook(MacPageLook(plain: true, column: most))
        let column = presenter.column(1200)
        #expect(abs(column.left - 14 - left) < 0.01, "\(column.left)")
        #expect(abs(column.right - right) < 0.01, "\(column.right)")
    }

    /// A chat laid out again in another font keeps the reader on the line they were on.
    @Test func theReaderStays() throws {
        let chat = (0..<60).map { TranscriptItem(id: "m\($0)", role: .assistant, kind: .text, string: "Bed \($0).\n\n```\nrake \($0)\n```\n") }
        let host = try PaneHost(items: chat), viewport = host.view.surface.viewport
        let presenter = try #require(host.document.presenter as? MacAgentPanePresenter)
        viewport.setOffset(host.document.top(of: host.document.firstBlock(ofItem: 30)) + 10, byReader: true)
        _ = viewport.frame()
        let anchor = viewport.anchorBlock
        presenter.setLook(MacPageLook(plain: true, column: 640, mono: ["Courier New"]))
        viewport.relayout()
        _ = viewport.frame()
        #expect(viewport.anchorBlock == anchor && !viewport.followsBottom)
    }
}
#endif
