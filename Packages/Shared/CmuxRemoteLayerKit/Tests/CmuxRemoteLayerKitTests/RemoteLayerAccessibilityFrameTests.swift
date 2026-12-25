import AppKit
import CmuxRemoteLayerWire
import Testing
@testable import CmuxRemoteLayerKit

/// 2026-12-15 app campaign (22-logtail): a SwiftUI list of a few hundred log lines gave rows with no frame
/// (`NSRect.null`, an infinite origin). JSON has no infinity, so the whole `axTree` message failed to encode: the helper
/// sent `unencodable` instead, and cmux kept a stale tree. A node with no finite frame now goes with an empty one.
@Suite("A node with no frame keeps the tree encodable")
@MainActor
struct RemoteLayerAccessibilityFrameTests {
    /// An element whose frame AppKit cannot say, as a row a lazy list has not laid out.
    final class Unplaced: NSView {
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .row }
        override func accessibilityFrame() -> NSRect { .null }
    }

    @Test("the tree encodes, and the node has an empty frame")
    func encodes() throws {
        let window = RemoteLayerWindow(size: NSSize(width: 300, height: 200))
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let row = Unplaced(frame: NSRect(x: 0, y: 0, width: 300, height: 20))
        content.addSubview(row)
        window.contentView = content
        let tree = RemoteLayerAccessibility(window: window).snapshot()
        let node = try #require(tree.first { $0.role == NSAccessibility.Role.row.rawValue })
        #expect(node.x.isFinite && node.y.isFinite)
        #expect(node.width == 0 && node.height == 0)
        let wire = String(decoding: RemoteLayerFraming.encode(.accessibilityTree(.init(nodes: tree))), as: UTF8.self)
        #expect(!wire.contains("unencodable"))
        #expect(wire.contains("axTree"))
    }

    @Test("a finite frame is kept as it is")
    func finite() {
        let frame = NSRect(x: 4, y: 5, width: 6, height: 7)
        #expect(RemoteLayerAccessibility.finite(frame) == frame)
        #expect(RemoteLayerAccessibility.finite(.null) == .zero)
        #expect(RemoteLayerAccessibility.finite(NSRect(x: 0, y: 0, width: CGFloat.nan, height: 1)) == .zero)
    }
}
