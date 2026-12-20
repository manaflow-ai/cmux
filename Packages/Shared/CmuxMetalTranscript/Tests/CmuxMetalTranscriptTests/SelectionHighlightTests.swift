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

    /// The Mac pane's fill: the host's theme colour, fit to what the selection's ends sit on, as the page's adaptive
    /// `::selection` (verifier on 7ca739a: from a prompt bubble into a reply React drew #99C5EB, Metal a dark blue from
    /// the app theme rather than the pane's).
    @Test func theFillIsThePanesColourFitToABubble() throws {
        let presenter = MacAgentPanePresenter()
        let view = try #require(MetalTranscriptNSView(presenter: presenter))
        view.appearance = NSAppearance(named: .aqua)
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems([
            TranscriptItem(id: "u", role: .user, kind: .text, text: Array("Can pane index scroll metal render.\n".utf8)),
            TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array("offset tests step retries row.\n".utf8)),
        ])
        let surface = view.surface
        let visible = surface.viewport.frame().blocks
        let last = try #require(visible.last)
        // The selection's quads: the square fills a build with no selection does not draw (a bubble's fill is one too).
        func fills(from first: Int) -> [SIMD4<Float>] {
            let end = TranscriptPosition(block: last.index, index: (last.block.text as NSString).length)
            let selection = TranscriptSelection(anchor: TranscriptPosition(block: first, index: 0), focus: end)
            surface.renderer.build(visible, document: surface.document, overlay: .init(), scale: 1, width: 800)
            let unselected = surface.renderer.instances.filter { $0.kind == 2 }.map(\.color)
            surface.renderer.build(visible, document: surface.document, overlay: .init(selection: selection), scale: 1,
                                   width: 800)
            return surface.renderer.instances.filter { $0.kind == 2 && !unselected.contains($0.color) }.map(\.color)
        }
        func near(_ fill: SIMD4<Float>, _ hex: UInt32) -> Bool {
            let want = RGBA(hex: hex)
            return abs(fill.x - want.r) < 1.5 / 255 && abs(fill.y - want.g) < 1.5 / 255 && abs(fill.z - want.b) < 1.5 / 255
        }
        // The default theme: #ACD9FF on the page alone, #99C5EB once an end sits in the bubble (React's measured fills).
        let bubble = try #require(visible.first { surface.document.items[Int(surface.document.blocks[$0.index].item)].role == .user })
        let fromBubble = fills(from: bubble.index)
        #expect(!fromBubble.isEmpty && fromBubble.allSatisfy { near($0, 0x99C5EB) }, "\(fromBubble)")
        let pageOnly = fills(from: last.index)
        #expect(!pageOnly.isEmpty && pageOnly.allSatisfy { near($0, 0xACD9FF) }, "\(pageOnly)")
        // The host's theme colour reaches the fill.
        #expect(presenter.setSelectionBase((RGBA(hex: 0xA8E6A1), RGBA(hex: 0xA8E6A1))))
        view.refreshPalette()
        let themed = fills(from: last.index)
        #expect(!themed.isEmpty && themed.allSatisfy { near($0, 0xA8E6A1) }, "\(themed)")
    }
}
#endif
