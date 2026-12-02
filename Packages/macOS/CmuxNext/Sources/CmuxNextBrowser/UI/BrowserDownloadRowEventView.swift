public import AppKit
import CmuxNextDesign

/// A downloads row's pointer (the glass downloads popup's SwiftUI rows): a click opens the finished file, a drag
/// carries it out as a file URL, a right-click shows the row's menu in the row's light or dark look.
public final class BrowserDownloadRowEventView: NSView, NSDraggingSource {
    public var fileProvider: () -> URL? = { nil }
    public var menuProvider: () -> NSMenu? = { nil }
    public var onOpen: (URL) -> Void = { _ in }
    public var onHover: (Bool) -> Void = { _ in }
    private var downEvent: NSEvent?
    private var dragged = false
    private var tracking: NSTrackingArea?

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .assumeInside], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    public override func mouseEntered(with event: NSEvent) { onHover(true) }
    public override func mouseExited(with event: NSEvent) { onHover(false) }

    public override func mouseDown(with event: NSEvent) {
        downEvent = event
        dragged = false
    }

    public override func mouseDragged(with event: NSEvent) {
        guard !dragged, let down = downEvent else { return }
        let start = down.locationInWindow, now = event.locationInWindow
        guard hypot(now.x - start.x, now.y - start.y) >= 3, let file = fileProvider() else { return }
        dragged = true
        let item = NSDraggingItem(pasteboardWriter: file as NSURL)
        let icon = NSWorkspace.shared.icon(forFile: file.path(percentEncoded: false))
        icon.size = NSSize(width: 32, height: 32)
        let point = convert(down.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32), contents: icon)
        beginDraggingSession(with: [item], event: down, source: self)
    }

    public override func mouseUp(with event: NSEvent) {
        defer { downEvent = nil }
        guard !dragged, bounds.contains(convert(event.locationInWindow, from: nil)), let file = fileProvider() else { return }
        onOpen(file)
    }

    /// The row's right-click menu: a standard macOS menu in this row's light or dark look.
    public func themedMenu() -> NSMenu? { menuProvider()?.themeRows(in: themeScope.fullStrength) }

    public override func rightMouseDown(with event: NSEvent) {
        guard let menu = themedMenu() else { return super.rightMouseDown(with: event) }
        NSMenu.popUpContextMenu(menu.withoutSystemItems(), with: event, for: self)
    }

    public func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic] : [.copy, .generic, .link]
    }
}
