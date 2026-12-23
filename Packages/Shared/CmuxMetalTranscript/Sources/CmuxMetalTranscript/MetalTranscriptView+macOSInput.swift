#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore

/// Pointer input on the Mac, matching what a web page's text does:
/// - press-drag selects by character; a double click selects a word and its drag extends by words; a triple
///   click selects a paragraph (a code line) and its drag extends by paragraphs;
/// - shift-click extends the selection from its anchor;
/// - holding the pointer past the top or bottom edge keeps scrolling (faster the further past) and extends;
/// - a press inside the selection and a drag carries the text out (to the composer, Notes, a terminal); a plain
///   click there clears it;
/// - the context menu: Look Up, Copy, Copy Link, Open Link, Select All, and the system's Services. A right
///   click outside the selection selects the word under it first, as Safari and Chrome do;
/// - a force click (or three-finger tap) looks up the word under the pointer;
/// - the I-beam over text, the pointing hand over links, the arrow over padding and card chrome.
/// The transcript stops following a streaming reply while a press is held, so the text under the pointer stays
/// still.
extension MetalTranscriptNSView: NSDraggingSource, NSMenuItemValidation, NSServicesMenuRequestor {
    /// Where the pointer is, in the transcript's own points.
    private func point(_ event: NSEvent) -> CGPoint { inPage(convert(event.locationInWindow, from: nil)) }

    // MARK: Scrolling

    /// Wheel and trackpad, momentum included (the system sends the momentum phase as more events). A line-based
    /// wheel moves 16 pt a line. Content moves under a still pointer, so the hovered control follows it.
    override public func scrollWheel(with event: NSEvent) {
        let line: CGFloat = (event.hasPreciseScrollingDeltas ? 1 : 16) / zoom
        let notch = event.phase.isEmpty && event.momentumPhase.isEmpty
        wheel(by: CGVector(dx: event.scrollingDeltaX * line, dy: event.scrollingDeltaY * line), at: point(event),
              begins: notch || !event.phase.isDisjoint(with: [.began, .mayBegin]), notch: notch)
    }

    /// What a wheel gesture scrolls.
    enum WheelTarget {
        case transcript, box(TranscriptViewport.SidewaysHit), run(String)
    }

    /// One wheel event at `point`. A gesture scrolls one thing to its end, momentum included, picked by the way it first
    /// moves, as Chromium latches one: a sideways swipe over a table or card with more past its edge scrolls that, one up
    /// or down over a long output, diff or run of calls with more that way scrolls it, anything else the transcript. Over an
    /// edited-files card's files a gesture moves the transcript until the card is in view, then the files, then the
    /// transcript again (``TranscriptViewport/splitWheel(_:over:)``). `begins`: a new gesture, or a wheel's `notch` (Shift
    /// turns those sideways).
    func wheel(by delta: CGVector, at point: CGPoint, begins: Bool, notch: Bool = false) {
        if begins { wheelTarget = nil }
        if wheelTarget == nil, delta != .zero {
            let box = abs(delta.dx) > abs(delta.dy) ? surface.viewport.sidewaysBox(at: point) : nil
            wheelTarget = box.map { .box($0) } ?? surface.viewport.scrollBox(at: point, by: -Double(delta.dy)).map { .run($0) } ?? .transcript
        }
        if case .box(let hit) = wheelTarget {
            surface.viewport.sideways.glides = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            surface.scrollSideways(surface.viewport.sidewaysBox(at: point).flatMap { $0.key == hit.key ? $0 : nil } ?? hit,
                                   by: -delta.dx)
        } else if case .run(let key) = wheelTarget {
            if let split = surface.viewport.splitWheel(-Double(delta.dy), over: key) {
                // A notch moves one thing.
                let whole = notch && (split.bring != 0 || split.box == 0)
                surface.scroll(by: whole ? -Double(delta.dy) : split.bring)
                if !whole { surface.scrollBox(key, by: split.box) }
                if !notch { surface.scroll(by: split.after) }
            } else {
                surface.scrollBox(key, by: -Double(delta.dy))
            }
        } else {
            surface.scroll(by: -Double(delta.dy))
        }
        pointer = point
        if pressedControl == nil {
            let control = surface.viewport.control(at: point)
            if control != surface.hoveredControl { surface.hoveredControl = control }
            surface.hover(at: point)
        }
        if let dragging = dragPointer { surface.extendSelection(to: dragging) }
        setNeedsRedraw()
    }

    // MARK: Press, drag, release

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = point(event)
        pointer = point
        surface.hover(at: point)
        mouseDownPoint = point
        pressedInsideSelection = false
        if event.clickCount == 1, let control = surface.viewport.control(at: point) {
            // A press on a button collapses the page's selection, as a browser's does: a selection left over the line
            // a disclosure opens would otherwise cover the rows it shows (verify ea00197c agentmsg-open).
            surface.selection = nil
            pressedControl = control
            surface.hoveredControl = control
            surface.controlPressed = true
            setNeedsRedraw()
            return
        }
        let shift = event.modifierFlags.contains(.shift)
        let granularity: TranscriptSelectionGranularity = switch event.clickCount {
        case 2: .word
        case 3...: .paragraph
        default: .character
        }
        if granularity == .character, !shift, let selection = surface.selection,
           let position = surface.viewport.position(at: point), selection.contains(position) {
            pressedInsideSelection = true // decided on drag (carry it out) or release (clear)
            return
        }
        surface.beginSelection(at: point, granularity: granularity, extending: shift)
        dragPointer = point
        setNeedsRedraw()
    }

    override public func mouseDragged(with event: NSEvent) {
        let point = point(event)
        if let pressed = pressedControl {
            // Shows pressed only while the pointer is still on it.
            surface.controlPressed = surface.viewport.control(at: point) == pressed
            setNeedsRedraw()
            return
        }
        if pressedInsideSelection {
            guard let down = mouseDownPoint, hypot(point.x - down.x, point.y - down.y) >= 4,
                  let text = surface.selectedText else { return }
            pressedInsideSelection = false
            beginDraggingText(text, from: down, event: event)
            return
        }
        guard surface.isSelecting else { return }
        dragPointer = point
        surface.extendSelection(to: point)
        setNeedsRedraw() // also wakes the link, which autoscrolls while the pointer is past an edge
    }

    override public func mouseUp(with event: NSEvent) {
        let point = point(event)
        pointer = point
        defer { mouseDownPoint = nil; dragPointer = nil; pressedInsideSelection = false; pressedControl = nil }
        if let pressed = pressedControl {
            surface.controlPressed = false
            let released = surface.viewport.control(at: point)
            surface.hoveredControl = released
            if released == pressed { press(pressed) }
            setNeedsRedraw()
            return
        }
        if pressedInsideSelection {
            surface.selection = nil
            setNeedsRedraw()
        }
        surface.endSelection()
        setNeedsRedraw()
        guard event.clickCount == 1, !event.modifierFlags.contains(.shift), let down = mouseDownPoint,
              hypot(point.x - down.x, point.y - down.y) < 3, let url = surface.link(at: point) else { return }
        open(url)
    }

    func open(_ url: URL) {
        if let onOpenLink { onOpenLink(url) } else { NSWorkspace.shared.open(url) }
    }

    // MARK: Copy, Select All, Services

    /// Markdown as the plain text and clean HTML beside it, as the web pane's copy writes (TranscriptCopy.swift).
    @objc public func copy(_ sender: Any?) {
        guard let clipboard = surface.selectionClipboard else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(clipboard.plain, forType: .string)
        if let html = clipboard.html { pasteboard.setString(html, forType: .html) }
    }

    @objc public override func selectAll(_ sender: Any?) {
        surface.selectAll()
        setNeedsRedraw()
    }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(lookUpSelection(_:)): surface.selectedText != nil
        case #selector(selectAll(_:)): surface.document.blockCount > 0
        case #selector(paste(_:)), #selector(pasteAsPlainText(_:)), #selector(pasteAsRichText(_:)): onPaste != nil
        default: true
        }
    }

    override public func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                        returnType: NSPasteboard.PasteboardType?) -> Any? {
        if returnType == nil, sendType == .string, surface.selectedText != nil { return self }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    public func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.string), let text = surface.selectedText else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    // MARK: Context menu and Look Up

    override public func menu(for event: NSEvent) -> NSMenu? {
        let point = point(event)
        if let position = surface.viewport.position(at: point), !(surface.selection?.contains(position) ?? false) {
            surface.selectWord(at: point)
            setNeedsRedraw()
        }
        let menu = NSMenu()
        if let text = surface.selectedText {
            let shown = text.count > 24 ? String(text.prefix(24)) + "…" : text
            let lookUp = NSMenuItem(title: String(localized: "Look Up “\(shown.replacingOccurrences(of: "\n", with: " "))”"),
                                    action: #selector(lookUpSelection(_:)), keyEquivalent: "")
            lookUp.representedObject = NSValue(point: inView(point))
            menu.addItem(lookUp)
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Copy"), action: #selector(copy(_:)), keyEquivalent: "")
        }
        if let url = surface.link(at: point) {
            let copyLink = NSMenuItem(title: String(localized: "Copy Link"), action: #selector(copyLink(_:)), keyEquivalent: "")
            copyLink.representedObject = url
            menu.addItem(copyLink)
            let openLink = NSMenuItem(title: String(localized: "Open Link"), action: #selector(openLink(_:)), keyEquivalent: "")
            openLink.representedObject = url
            menu.addItem(openLink)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(withTitle: String(localized: "Select All"), action: #selector(selectAll(_:)), keyEquivalent: "")
        for item in menu.items where item.action != nil { item.target = self }
        return menu
    }

    @objc private func lookUpSelection(_ sender: NSMenuItem) {
        guard let text = surface.selectedText else { return }
        let at = (sender.representedObject as? NSValue)?.pointValue ?? .zero
        showDefinition(for: NSAttributedString(string: text), at: at)
    }

    @objc private func copyLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    @objc private func openLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        open(url)
    }

    override public func quickLook(with event: NSEvent) {
        let point = point(event)
        guard let word = surface.word(at: point) else { return }
        showDefinition(for: NSAttributedString(string: word), at: inView(point))
    }

    // MARK: Dragging the selection out

    private func beginDraggingText(_ text: String, from start: CGPoint, event: NSEvent) {
        let point = inView(start)
        let item = NSDraggingItem(pasteboardWriter: text as NSString)
        let preview = String(text.prefix(80)).replacingOccurrences(of: "\n", with: " ")
        let attributed = NSAttributedString(string: preview, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        let size = attributed.size()
        let image = NSImage(size: NSSize(width: ceil(size.width) + 8, height: ceil(size.height) + 4), flipped: false) { rect in
            attributed.draw(at: NSPoint(x: 4, y: 2))
            return !rect.isEmpty
        }
        item.setDraggingFrame(NSRect(x: point.x, y: point.y - image.size.height / 2, width: image.size.width,
                                     height: image.size.height), contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    public func draggingSession(_ session: NSDraggingSession,
                                sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    // MARK: Cursor

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    override public func cursorUpdate(with event: NSEvent) { updateCursor(at: point(event)) }
    override public func mouseMoved(with event: NSEvent) {
        let point = point(event)
        pointer = point
        let control = surface.viewport.control(at: point)
        if control != surface.hoveredControl {
            surface.hoveredControl = control
            setNeedsRedraw()
        }
        hover(at: point)
        updateCursor(at: point)
    }

    override public func mouseExited(with event: NSEvent) {
        pointer = nil
        if surface.hoveredControl != nil, !surface.controlPressed {
            surface.hoveredControl = nil
            setNeedsRedraw()
        }
        hover(at: nil)
    }

    private func hover(at point: CGPoint?) {
        let (item, card, link, revealed) = (surface.hoveredItem, surface.hoveredCard, surface.hoveredLink, surface.revealed)
        surface.hover(at: point)
        if surface.hoveredItem != item || surface.hoveredCard != card || surface.hoveredLink != link || surface.revealed != revealed {
            setNeedsRedraw()
        }
    }

    private func updateCursor(at point: CGPoint) {
        if surface.hoveredControl != nil || surface.link(at: point) != nil {
            NSCursor.pointingHand.set()
        } else if surface.viewport.isText(at: point) {
            NSCursor.iBeam.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    // MARK: Accessibility

    override public func accessibilitySelectedText() -> String? { surface.selectedText }
}
#endif
