#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import QuartzCore
import Testing

/// The transcript in a page that is zoomed (Command-Plus, Interface Scale, Agent Chat Zoom). Up to 65217beb Metal drew every chat at
/// 100 %, so beside a zoomed composer its text stayed small and its column wide.
@MainActor @Suite("Zoom")
struct ZoomTests {
    static let words = "Rake the oak beds before the frost comes, then water them. See the [garden notes](https://example.com/notes) first."

    static func host(_ zoom: CGFloat, _ size: NSSize) throws -> (host: PaneHost, presenter: MacAgentPanePresenter) {
        let host = try PaneHost(items: [TranscriptItem(id: "a", role: .assistant, kind: .text, string: words)])
        let presenter = try #require(host.document.presenter as? MacAgentPanePresenter)
        presenter.zoom = zoom
        host.view.zoom = zoom
        host.view.setFrameSize(size)
        return (host, presenter)
    }

    /// The letters a frame draws, in device pixels of a 1x screen.
    static func letters(_ view: MetalTranscriptNSView) -> [CGRect] {
        let layer = CAMetalLayer()
        layer.bounds = view.bounds
        view.surface.setNeedsDraw()
        view.surface.drawIfNeeded(layer: layer, showsIndicator: false)
        return view.surface.renderer.instances.filter { $0.kind & 0xFF == 0 }
            .map { CGRect(x: CGFloat($0.origin.x), y: CGFloat($0.origin.y), width: CGFloat($0.size.x), height: CGFloat($0.size.y)) }
    }

    /// A pane 1.25 times as big at 125 % breaks its lines where the same chat does at 100 %, and draws all of it that much larger.
    @Test func zoomedTextIsTheSameTextLarger() throws {
        let plain = try Self.host(1, NSSize(width: 400, height: 300)).host, big = try Self.host(1.25, NSSize(width: 500, height: 375)).host
        #expect(plain.document.totalHeight == big.document.totalHeight && big.view.surface.viewport.height == 300)
        let small = Self.letters(plain.view), large = Self.letters(big.view)
        #expect(small.count > 80 && small.count == large.count)
        let off = zip(small, large).map { max(abs($0.minX * 1.25 - $1.minX), abs($0.minY * 1.25 - $1.minY)) }.max() ?? 0
        // Glyphs land on whole pixels in both.
        #expect(off < 2.5, "\(off) px off")
    }

    /// The column keeps its width on screen, as the page's does: 800 points at any zoom.
    @Test(arguments: [0.8, 1, 1.25, 2] as [CGFloat])
    func theColumnKeepsItsWidth(zoom: CGFloat) throws {
        let presenter = try Self.host(zoom, NSSize(width: 1800, height: 600)).presenter, column = presenter.column(1800 / zoom)
        let left = (column.left - 14) * zoom, right = column.right * zoom
        #expect(abs(left - 500) < 0.01, "\(left)")
        #expect(abs(right - 1300) < 0.01, "\(right)")
    }

    /// The pointer, a selection and VoiceOver's frames are where the text is drawn.
    @Test func thePointerFindsWhatItIsOver() throws {
        let host = try Self.host(1.5, NSSize(width: 600, height: 450)).host
        try host.click(host.find("frost", offset: 2), count: 2)
        #expect(host.view.surface.selectedText == "frost")
        try host.drag(from: host.find("oak"), to: host.end(of: "beds"))
        #expect(host.view.surface.selectedText == "oak beds")
        var opened: [URL] = []
        host.view.onOpenLink = { opened.append($0) }
        try host.click(host.find("notes", offset: 2), count: 1)
        #expect(opened.map(\.absoluteString) == ["https://example.com/notes"])
        _ = Self.letters(host.view)
        let link = try #require(host.view.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityElement }.first { $0.accessibilityRole() == .link })
        let at = try host.point(host.find("notes", offset: 2)), frame = link.accessibilityFrameInParentSpace()
        #expect(frame.contains(NSPoint(x: at.x, y: 450 - at.y)), "\(frame)")
    }
}
#endif
