#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Show more and Show less leave the reader where they are, as React's do (PromptText.tsx, `holdBlock`). Up to 9f28fcac a press held
/// the top of its row whether it was in view or not: Show less under a long prompt closed it up past the view, its button with it.
@MainActor @Suite("A pressed control keeps its place")
struct HeldControlTests {
    static let prose = String(repeating: "A line of prose about the garden, long enough to fill the column and wrap onto a second line.\n\n", count: 20)

    /// A prompt of `lines` lines between two long replies, its row's top `top` from the view's.
    static func view(_ lines: Int, open: Bool, top: Double) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems([TranscriptItem(id: "before", role: .assistant, kind: .text, string: prose), try PromptPieceTests.long(lines, open: open),
                       TranscriptItem(id: "after", role: .assistant, kind: .text, string: prose)])
        let document = view.surface.document
        for block in 0..<document.blockCount { _ = document.laidBlock(block) }
        view.surface.viewport.setTop(item: 1, within: -top)
        _ = view.surface.viewport.frame()
        return view
    }

    /// The control named `label` in the bubble, and where in the view the pointer first meets it.
    static func button(_ view: MetalTranscriptNSView, _ label: String) throws -> (ref: TranscriptControlRef, y: Double) {
        let viewport = view.surface.viewport
        for y in stride(from: 0.0, to: viewport.height, by: 0.25) {
            guard let ref = viewport.control(at: CGPoint(x: 770, y: y)), view.surface.document.control(ref)?.control.label == label else { continue }
            return (ref, y)
        }
        throw Missing(label: label)
    }

    struct Missing: Error { var label: String }

    /// Presses `label`, which opens or closes the prompt of `lines` lines, and draws.
    static func press(_ view: MetalTranscriptNSView, _ label: String, lines: Int, opens: Bool) throws {
        let item = try PromptPieceTests.long(lines, open: opens), ref = try button(view, label).ref
        view.onControl = { [weak view] id, action in
            #expect(id == "ask" && action == "toggle")
            view?.keepingItem(id) { view?.replaceItem(at: 1, with: item) }
        }
        view.press(ref)
        for _ in 0..<3 { _ = view.surface.viewport.frame() }
    }

    static func top(_ view: MetalTranscriptNSView) -> Double {
        view.surface.document.top(of: view.surface.document.firstBlock(ofItem: 1)) - view.surface.viewport.offset
    }

    /// Scrolled down to its Show less, the prompt closes up into the button.
    @Test func showLessStaysUnderThePointer() throws {
        let view = try Self.view(60, open: true, top: -1_100), before = try Self.button(view, "Show less").y
        #expect(before > 200)
        try Self.press(view, "Show less", lines: 60, opens: false)
        let after = try Self.button(view, "Show more").y
        #expect(abs(after - before) < 0.5)
    }

    /// With the bubble's top in view that stays instead, also when the row's room over it is not.
    @Test(arguments: [40.0, -20])
    func aBubbleInViewKeepsItsTop(top: Double) throws {
        let view = try Self.view(22, open: true, top: top)
        try Self.press(view, "Show less", lines: 22, opens: false)
        #expect(abs(Self.top(view) - top) < 0.5)
    }

    /// Show more grows the words down from where they are, and a Show less right after puts the view back; after a scroll it is the
    /// button that stays.
    @Test func showLessUndoesShowMore() throws {
        let view = try Self.view(24, open: false, top: -200), more = try Self.button(view, "Show more").y
        try Self.press(view, "Show more", lines: 24, opens: true)
        let less = try Self.button(view, "Show less").y
        #expect(abs(Self.top(view) + 200) < 0.5)
        #expect(less > more + 60)
        try Self.press(view, "Show less", lines: 24, opens: false)
        let undone = try Self.button(view, "Show more").y
        #expect(abs(undone - more) < 0.5)
        #expect(abs(Self.top(view) + 200) < 0.5)
        try Self.press(view, "Show more", lines: 24, opens: true)
        view.surface.viewport.scroll(by: 30)
        try Self.press(view, "Show less", lines: 24, opens: false)
        let scrolled = try Self.button(view, "Show more").y
        #expect(abs(scrolled - (less - 30)) < 0.5)
    }
}
#endif
