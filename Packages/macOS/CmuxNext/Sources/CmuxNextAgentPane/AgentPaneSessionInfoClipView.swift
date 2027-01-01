import AppKit

/// Flipped clip view notifying ``AgentPaneSessionInfoContent`` on scroll and resize geometry changes.
final class SessionInfoClipView: NSClipView {
    var onGeometryChange: (() -> Void)?

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(newOrigin)
        onGeometryChange?()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onGeometryChange?()
    }
}
