#if DEBUG
import AppKit
import CmuxNextDesign

@MainActor
final class TerminalPreviewToolbar: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 420, height: 34) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.controlBackgroundColor.withAlphaComponent(0.96).setFill()  // glass-opaque-allow: DEBUG fixture chrome surface keeps toolbar text legible
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        NSString(string: "demo  ·  zsh  ·  120 × 36").draw(at: CGPoint(x: 14, y: 9), withAttributes: [
            .font: Typography.system(.monospaced, size: TypeScale.caption, weight: TypeScale.emphasis),
            .foregroundColor: NSColor.labelColor,
        ])
    }
}
#endif
