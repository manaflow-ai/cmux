import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite("ExtensionsMenu highlight path & label metrics caches")
struct ExtensionsMenuDrawAndLayoutCacheTests {
    @Test("ExtensionsMenuHoverButton reuses highlight NSBezierPath for unchanged bounds and invalidates on resize")
    func reusesHoverButtonHighlightPath() {
        let button = ExtensionsMenuHoverButton(
            image: nil, imageSize: 16, imageBox: 20, title: "1Password", detail: true,
            insets: NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        )
        button.frame = NSRect(x: 0, y: 0, width: 220, height: 36)
        button.layoutSubtreeIfNeeded()
        let first = button.highlightPath()
        let second = button.highlightPath()
        #expect(second === first)

        let width1 = button.preferredWidth
        let width2 = button.preferredWidth
        #expect(width1 == width2 && width1 > 28)

        button.frame = NSRect(x: 0, y: 0, width: 260, height: 36)
        let resized = button.highlightPath()
        #expect(resized !== first)
    }
}
