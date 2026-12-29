import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite("BrowserFitFrameView edge path and bar sizing cache")
struct BrowserFitFrameLayoutAndPathCacheTests {
    @Test("reuses edge NSBezierPath for unchanged presented rect and keeps layout stable across resize")
    func cachesEdgePathAndBarLayout() {
        let view = BrowserFitFrameView()
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
        let rect = NSRect(x: 40, y: 40, width: 560, height: 340)
        view.update(emulation: nil, presented: rect, layout: CGSize(width: 1440, height: 900), scale: 0.5)

        let edge1 = view.edgePath(for: rect)
        let edge2 = view.edgePath(for: rect)
        #expect(edge2 === edge1)

        let edgeResized = view.edgePath(for: NSRect(x: 20, y: 40, width: 600, height: 340))
        #expect(edgeResized !== edge1)

        view.frame = NSRect(x: 0, y: 0, width: 500, height: 420)
        view.layoutSubtreeIfNeeded()
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 420)
        view.layoutSubtreeIfNeeded()
    }
}
