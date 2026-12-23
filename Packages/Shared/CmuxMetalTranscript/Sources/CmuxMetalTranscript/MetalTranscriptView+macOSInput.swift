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
/// - a right click opens the menu (MetalTranscriptView+macOSMenu.swift);
/// - a force click (or three-finger tap) looks up the word under the pointer;
/// - the I-beam over text, the pointing hand over links, the arrow over padding and card chrome.
/// The transcript stops following a streaming reply while a press is held, so the text under the pointer stays
/// still.
extension MetalTranscriptNSView: NSDraggingSource, NSMenuItemValidation, NSServicesMenuRequestor {
    /// Where the pointer is, in the transcript's own points.
    private func point(_ event: NSEvent) -> CGPoint { inPage(convert(event.locationInWindow, from: nil)) }

    // MARK: Scrolling

    /// Wheel and trackpad, momentum included (the system sends the momentum phase as more events). Content moves under a still
    /// pointer, so the hovered control follows it.
    override public func scrollWheel(with event: NSEvent) {
        // A mouse's wheel counts lines, each 40 px of a page in Chromium and WebKit.
        let line: CGFloat = (event.hasPreciseScrollingDeltas ? 1 : 40) / zoom
        let notch = event.phase.isEmpty && event.momentumPhase.isEmpty
        wheel(by: CGVector(dx: event.scrollingDeltaX * line, dy: event.scrollingDeltaY * line), at: point(event),
              begins: notch || !event.phase.isDisjoint(with: [.began, .mayBegin]), notch: notch, eases: !event.hasPreciseScrollingDeltas)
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
    /// turns those sideways). `eases`: a mouse's wheel, whose notches move the transcript over a glide.
    func wheel(by delta: CGVector, at point: CGPoint, begins: Bool, notch: Bool = false, eases: Bool = false) {
        if delta != .zero { onPointer?(.scrolled) }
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
                if whole { scroll(by: -Double(delta.dy), notch: eases) } else { surface.scroll(by: split.bring) }
                if !whole { surface.scrollBox(key, by: split.box) }
                if !notch { surface.scroll(by: split.after) }
            } else {
                surface.scrollBox(key, by: -Double(delta.dy))
            }
        } else {
            scroll(by: -Double(delta.dy), notch: eases)
        }
        pointer = point
        if pressedControl == nil, surface.notes.hovered == nil {
            let control = surface.viewport.control(at: point)
            if control != surface.hoveredControl { surface.hoveredControl = control }
            surface.hover(at: point)
        }
        if let dragging = dragPointer { surface.extendSelection(to: dragging) }
        setNeedsRedraw()
    }

    // MARK: Press, drag, release

    override public func mouseDown(with event: NSEvent) {
        // Control-click: the host's menu opened, or is about to (`menu(for:)` ran first).
        if menuTaken == event.timestamp { return }
        dismissTip()
        let point = point(event)
        pointer = point
        onPointer?(.pressed(point))
        if takesPress(at: point) { return }
        window?.makeFirstResponder(self)
        surface.hover(at: point)
        mouseDownPoint = point
        pressedInsideSelection = false
        surface.selectionRests = false
        // Every one of a few quick clicks on a button is a click on it, as in a browser; words that are one select on the second.
        if let control = surface.viewport.control(at: point), let button = surface.document.control(control)?.control, !button.isStill,
           event.clickCount == 1 || !button.isWords {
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
        if pressedNote != nil { return }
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
        if let pressed = pressedNote {
            pressedNote = nil
            if surface.notes.target(at: point) == pressed { press(pressed) }
            return
        }
        defer { mouseDownPoint = nil; dragPointer = nil; pressedInsideSelection = false; pressedControl = nil }
        if let pressed = pressedControl {
            surface.controlPressed = false
            let released = surface.viewport.control(at: point)
            surface.hoveredControl = released
            // One that went on before its release opens nothing (useAnchoredCollapse.ts `deliberateClick`).
            let strayed = mouseDownPoint.map { hypot(point.x - $0.x, point.y - $0.y) > 4 } ?? false
            if released == pressed, !strayed || surface.document.control(pressed)?.control.opens == false { press(pressed) }
            setNeedsRedraw()
            return
        }
        if pressedInsideSelection {
            surface.selection = nil
            setNeedsRedraw()
        }
        surface.endSelection()
        surface.selectionRests = true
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
        surface.selectionRests = true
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
        defer { tellPointer(point) }
        if hoverNote(at: point) {
            rest(at: nil)
            NSCursor.arrow.set()
            return
        }
        rest(at: point)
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
        onPointer?(.left(point(event)))
        rest(at: nil)
        hoverNote(at: nil)
        if surface.hoveredControl != nil, !surface.controlPressed {
            surface.hoveredControl = nil
            setNeedsRedraw()
        }
        hover(at: nil)
    }

    func hover(at point: CGPoint?) {
        surface.reveal.still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        surface.hover(at: point)
        if surface.needsDraw { startLink() }
    }

    private func updateCursor(at point: CGPoint) {
        let control = surface.hoveredControl.flatMap { surface.document.control($0)?.control }
        if control?.isOff == true {
            NSCursor.arrow.set()
        } else if control?.isStill == false || surface.link(at: point) != nil {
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
