#if DEBUG
import AppKit
import CmuxNextDesign

@MainActor
final class TerminalPreviewFooter: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 420, height: 28) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.controlBackgroundColor.withAlphaComponent(0.96).setFill()  // glass-opaque-allow: DEBUG fixture chrome surface keeps footer text legible
        bounds.fill()
        NSString(string: "Connected   UTF-8   LF   120 × 36").draw(at: CGPoint(x: 16, y: 7), withAttributes: [
            .font: Typography.system(.monospaced, size: TypeScale.caption, weight: TypeScale.regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }
}
#endif
