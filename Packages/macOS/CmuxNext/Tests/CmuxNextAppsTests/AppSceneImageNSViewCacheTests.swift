import AppKit
@testable import CmuxNextApps
import Testing

@MainActor
@Suite(.serialized)
struct AppSceneImageNSViewCacheTests {
    @Test func configureCachesImageLookupAndLayoutGuardsFrameWrites() {
        let imgA = NSImage(size: NSSize(width: 20, height: 10))
        let imgB = NSImage(size: NSSize(width: 40, height: 40))
        let nodeA = AppSceneNode(type: .image, props: ["src": .string("a.png"), "help": .string("First")])
        let nodeB = AppSceneNode(type: .image, props: ["src": .string("b.png"), "help": .string("Second")])

        let view = AppSceneImageNSView(id: "img", node: nodeA)
        var loads = 0
        var frameWrites = 0
        view.loadImage = { src, _ in
            loads += 1
            return src == "a.png" ? imgA : imgB
        }
        view.onLayoutFrameWrite = { frameWrites += 1 }

        view.configure(nodeA)
        #expect(loads == 1)
        #expect(view.contentHeight(width: 100) == 50)
        #expect(view.accessibilityLabel() == "First")

        // Repeat configure with identical src/bundleDirectory skips image lookup.
        view.configure(nodeA)
        #expect(loads == 1)

        // Changing src invalidates the image cache.
        view.configure(nodeB)
        #expect(loads == 2)
        #expect(view.contentHeight(width: 100) == 100)
        #expect(view.accessibilityLabel() == "Second")

        // External imageView drift invalidates the fast path and restores image.
        if let imageView = view.subviews.first as? NSImageView {
            imageView.image = nil
        }
        view.configure(nodeB)
        #expect(loads == 3)
        #expect(view.contentHeight(width: 100) == 100)

        // layoutContent skips redundant frame writes at unchanged rect.
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        view.layoutContent(in: rect)
        #expect(frameWrites == 1)
        view.layoutContent(in: rect)
        #expect(frameWrites == 1)
        view.layoutContent(in: CGRect(x: 0, y: 0, width: 120, height: 120))
        #expect(frameWrites == 2)
    }
}
