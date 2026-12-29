import AppKit
@testable import CmuxNextBrowser
import Testing

/// Verifies ``ExtensionsMenuHoverButton`` preserves exact frames across repeated layout passes.
@MainActor @Suite struct ExtensionsMenuLayoutGuardTests {
    @Test func hoverButtonKeepsStableFramesOnRepeatedLayout() {
        let button = ExtensionsMenuHoverButton(image: nil, imageSize: 16, imageBox: 24, title: "Example Extension",
                                               detail: true, insets: NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8))
        button.detailLabel.stringValue = "Can read and change site data"
        button.frame = NSRect(x: 0, y: 0, width: 260, height: 44)
        button.layout()
        let iconOrigin = button.imageView.frame.origin
        let titleFrame = button.titleLabel.frame
        let detailFrame = button.detailLabel.frame
        #expect(titleFrame.width > 0 && detailFrame.width > 0)

        button.layout()
        #expect(button.imageView.frame.origin == iconOrigin)
        #expect(button.titleLabel.frame == titleFrame)
        #expect(button.detailLabel.frame == detailFrame)
    }
}
