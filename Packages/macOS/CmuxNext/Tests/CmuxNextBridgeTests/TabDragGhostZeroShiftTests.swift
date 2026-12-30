import AppKit
@testable import CmuxNextBridge
import CmuxNextTestSupport
import QuartzCore
import Testing

@MainActor @Suite(.closesItsWindows) struct TabDragGhostZeroShiftTests {
    @Test func ghostLayersDisableImplicitActions() throws {
        let ghost = TabDragGhostPanel(tabImage: nil, tabSize: CGSize(width: 160, height: 28),
                                      grabOffset: CGPoint(x: 20, y: 14), aspect: 1.6, scale: 2, onGlass: false)
        defer { ghost.panel.closeAfterTest() }

        let root = try #require(ghost.panel.contentView)
        let overlay = try #require(root.layer?.sublayers?.last)
        let children = try #require(overlay.sublayers)
        #expect(children.count == 2)

        let expectedKeys = [
            "bounds", "position", "frame", "opacity", "contents",
            "shadowPath", "shadowOpacity", "shadowRadius", "shadowOffset",
            "cornerRadius", "transform", "sublayers",
        ]
        for layer in [overlay] + children {
            for key in expectedKeys {
                #expect(layer.actions?[key] is NSNull, "TabDragGhostPanel layer must suppress implicit \(key) action")
            }
        }
    }
}
