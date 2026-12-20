#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Testing

/// The selection highlight as the renderer builds it: what the page makes unselectable (`user-select: none`) shows
/// no highlight, as a web page draws none there and copy leaves it out.
@MainActor @Suite("Selection highlight")
struct SelectionHighlightTests {
    /// A drag across turns highlights the replies but not the "Worked for" label between them (verifier on 71af9a2:
    /// Metal highlighted the label, React does not).
    @Test func aDragAcrossTurnsLeavesTheWorkedForLabelUnlit() throws {
        let view = try #require(MetalTranscriptNSView())
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems([
            TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array("Before the work.\n".utf8)),
            TranscriptItem(id: "w", role: .assistant, kind: .tool, title: "Worked for 3s", status: .completed,
                           text: []),
            TranscriptItem(id: "b", role: .assistant, kind: .text, text: Array("After the work.\n".utf8)),
        ])
        let surface = view.surface
        let visible = surface.viewport.frame().blocks
        let document = surface.document
        let label = try #require(visible.first { document.blocks[$0.index].kind == .toolHeader })
        let last = try #require(visible.last)
        let selection = TranscriptSelection(anchor: TranscriptPosition(block: 0, index: 0),
                                            focus: TranscriptPosition(block: last.index,
                                                                      index: (last.block.text as NSString).length))

        let renderer = surface.renderer
        let lit = renderer.color(.selection)
        renderer.build(visible, document: document, overlay: .init(selection: selection), scale: 1, width: 800)
        let highlights = renderer.instances.filter { $0.kind == 2 && $0.color == lit }
        #expect(highlights.count >= 2, "both replies are highlighted")
        let labelTop = Float(label.y), labelBottom = Float(label.y + Double(label.block.height))
        let overLabel = highlights.filter { $0.origin.y < labelBottom && $0.origin.y + $0.size.y > labelTop }
        #expect(overLabel.isEmpty, "highlight over the Worked for label: \(overLabel.map(\.origin))")
    }
}
#endif
