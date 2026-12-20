#if os(macOS)
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CoreGraphics
import Testing

/// The Mac view at its event boundary: real NSEvents in, the reader's position out.
@MainActor @Suite("Mac transcript view")
struct MacTranscriptViewTests {
    /// A wheel or trackpad event scrolls the transcript (2026-12-20: moving the input code to its own file
    /// dropped `scrollWheel(with:)`, and the Mac view stopped scrolling at all).
    @Test func wheelScrollsTheTranscript() throws {
        let view = try #require(MetalTranscriptNSView())
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems(TranscriptFixtures.items(.mixed(count: 200)))
        let atBottom = view.surface.viewport.offset
        #expect(atBottom > 0)

        let up = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 120,
                                      wheel2: 0, wheel3: 0))
        view.scrollWheel(with: try #require(NSEvent(cgEvent: up)))
        #expect(view.surface.viewport.offset < atBottom)
        #expect(!view.surface.viewport.followsBottom)

        let down = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -100_000,
                                        wheel2: 0, wheel3: 0))
        view.scrollWheel(with: try #require(NSEvent(cgEvent: down)))
        #expect(view.surface.viewport.isAtBottom)
        #expect(view.surface.viewport.followsBottom)
    }
}
#endif
