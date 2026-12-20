#if os(macOS)
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CoreGraphics
import QuartzCore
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

    /// A copy across two replies takes the web pane's Markdown copy through the footer between them (Copy, Fork,
    /// Read aloud, More are the pane's buttons, not the conversation), and VoiceOver reads the footer as its
    /// buttons, not as a row naming its control ids (the verifier on cfda91f).
    @Test func aReplyFooterIsNotContent() throws {
        let field = MacAgentPaneMarks.field
        let footer = MacAgentPaneMarks.card + ["footer", "copy:a=action.copy", "fork:1=agent.fork"].joined(separator: field)
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.setItems([
            TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array("The fleet runs builds.\n".utf8)),
            TranscriptItem(id: "f", role: .assistant, kind: .tool, title: footer, text: []),
            TranscriptItem(id: "b", role: .assistant, kind: .text,
                           text: Array("See [fleet](https://cmux.dev/fleet) for more.\n".utf8)),
        ])
        func find(_ needle: String) throws -> TranscriptPosition {
            for block in 0..<document.blockCount {
                let range = (document.displayText(block) as NSString).range(of: needle)
                if range.location != NSNotFound { return TranscriptPosition(block: block, index: range.location) }
            }
            throw CocoaError(.fileReadUnknown)
        }
        var end = try find("for more")
        end.index += 3
        let copied = TranscriptSelection(anchor: try find("runs"), focus: end).clipboard(in: document)
        #expect(copied.plain == "runs builds.\n\nSee [fleet](https://cmux.dev/fleet) for")
        #expect(copied.html?.contains("<a href=\"https://cmux.dev/fleet\">fleet</a>") == true)

        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(600)
        let labels = TranscriptAccessibilityItem.visible(viewport.frame().blocks, document: document, width: 700)
            .map(\.label)
        #expect(labels.count == 2)
        #expect(!labels.contains { $0.contains("action.copy") })
    }

    /// VoiceOver finds a reply's links as links, with their URLs, as it finds the web pane's anchors (the
    /// verifier on 13ca128: the Metal view exposed each item only as static text).
    @Test func linksAreAccessibilityLinks() throws {
        let view = try #require(MetalTranscriptNSView())
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text,
                                      text: Array("Read [the docs](https://example.com/docs) first.\n".utf8))])
        let layer = try #require(view.layer as? CAMetalLayer)
        view.surface.drawIfNeeded(layer: layer, showsIndicator: false)

        let children = try #require(view.accessibilityChildren() as? [NSAccessibilityElement])
        let link = try #require(children.first { $0.accessibilityRole() == .link })
        #expect(link.accessibilityLabel() == "the docs")
        #expect(link.accessibilityURL() == URL(string: "https://example.com/docs"))
        #expect(link.accessibilityFrameInParentSpace().width > 0)
    }
}
#endif
