public import AppKit
import CmuxNextDesign
import CmuxRemoteLayerWire

/// The pane's input, sent to the helper. cmux's key router has already taken every key bound to a cmux action, so
/// what reaches these methods is the helper's. Keys for a helper whose first responder takes text go through cmux's
/// own input method context (``NSTextInputClient`` below), so dead keys, Pinyin, Kana, the emoji viewer and dictation
/// compose here and the helper gets the result; other keys go raw.
extension RemoteLayerPaneView {
    // MARK: Mouse

    /// A point in the pane: points from the top left.
    func panePoint(_ event: NSEvent) -> NSPoint {
        let local = convert(event.locationInWindow, from: nil)
        return NSPoint(x: local.x, y: bounds.height - local.y)
    }

    private func mouse(_ event: NSEvent, _ kind: RemoteLayerMessage.MouseKind, button: Int) {
        let point = panePoint(event)
        let hasClicks = kind == .down || kind == .up
        if hasClicks { RemoteLayerLatencyTrace(pane: contextID).mark("cmux.input", seq: (session?.sentSeq ?? 0) + 1, event: event.timestamp) }
        session?.send { seq in
            .mouse(.init(seq: seq, kind: kind, x: point.x, y: point.y, button: button, buttonNumber: event.buttonNumber,
                         clicks: hasClicks ? event.clickCount : 0, modifiers: event.modifierFlags.rawValue,
                         pressure: hasClicks || kind == .dragged ? Double(event.pressure) : 0))
        }
    }

    public override func mouseDown(with event: NSEvent) {
        FocusRoute(.person, "a click in an any-content pane").moveKeyboard(in: window, to: self)
        mouse(event, .down, button: 0)
    }

    public override func mouseUp(with event: NSEvent) { mouse(event, .up, button: 0) }
    public override func mouseDragged(with event: NSEvent) { mouse(event, .dragged, button: 0) }

    public override func rightMouseDown(with event: NSEvent) {
        FocusRoute(.person, "a right click in an any-content pane").moveKeyboard(in: window, to: self)
        mouse(event, .down, button: 1)
    }

    public override func rightMouseUp(with event: NSEvent) { mouse(event, .up, button: 1) }
    public override func rightMouseDragged(with event: NSEvent) { mouse(event, .dragged, button: 1) }
    public override func otherMouseDown(with event: NSEvent) { mouse(event, .down, button: 2) }
    public override func otherMouseUp(with event: NSEvent) { mouse(event, .up, button: 2) }
    public override func otherMouseDragged(with event: NSEvent) { mouse(event, .dragged, button: 2) }

    public override func mouseMoved(with event: NSEvent) {
        if !pointerInside { pointerEntered(event) }
        mouse(event, .moved, button: 0)
    }

    public override func mouseEntered(with event: NSEvent) { pointerEntered(event) }

    func pointerEntered(_ event: NSEvent) {
        pointerInside = true
        cursor.set()
        mouse(event, .entered, button: 0)
    }

    public override func mouseExited(with event: NSEvent) {
        guard pointerInside else { return }
        pointerInside = false
        NSCursor.arrow.set()
        mouse(event, .exited, button: 0)
    }

    // MARK: Scroll and gestures

    public override func scrollWheel(with event: NSEvent) {
        let point = panePoint(event)
        session?.send { seq in
            .scroll(.init(seq: seq, x: point.x, y: point.y, dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                          precise: event.hasPreciseScrollingDeltas, phase: event.phase.rawValue, momentum: event.momentumPhase.rawValue,
                          modifiers: event.modifierFlags.rawValue))
        }
    }

    private func gesture(_ event: NSEvent, _ kind: RemoteLayerMessage.GestureKind) {
        let point = panePoint(event)
        session?.send { seq in
            .gesture(.init(seq: seq, kind: kind, x: point.x, y: point.y, phase: event.phase.rawValue,
                           magnification: kind == .magnify ? event.magnification : 0, rotation: kind == .rotate ? Double(event.rotation) : 0,
                           dx: kind == .swipe ? event.deltaX : 0, dy: kind == .swipe ? event.deltaY : 0,
                           pressure: kind == .pressure ? Double(event.pressure) : 0, stage: kind == .pressure ? event.stage : 0,
                           modifiers: event.modifierFlags.rawValue))
        }
    }

    public override func magnify(with event: NSEvent) { gesture(event, .magnify) }
    public override func rotate(with event: NSEvent) { gesture(event, .rotate) }
    public override func swipe(with event: NSEvent) { gesture(event, .swipe) }
    public override func smartMagnify(with event: NSEvent) { gesture(event, .smartMagnify) }
    public override func pressureChange(with event: NSEvent) { gesture(event, .pressure) }

    // MARK: Keys

    public override func keyDown(with event: NSEvent) {
        // A text-taking first responder: the input method decides (it may compose, then send insertText or doCommand).
        if textState.accepts || hasMarkedText(), inputContext?.handleEvent(event) == true { return }
        rawKey(event, .down)
    }

    public override func keyUp(with event: NSEvent) {
        if textState.accepts || hasMarkedText() { return }
        rawKey(event, .up)
    }

    public override func flagsChanged(with event: NSEvent) {
        rawKey(event, .flagsChanged)
    }

    /// A Command or Control key no cmux binding took (the key router decided every bound one before any view): the
    /// helper's, as a key equivalent. The Edit shortcuts go as Edit actions, since a helper may have no menu bar.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown, contextID != 0 else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) || flags.contains(.control) else { return false }
        if flags.subtracting([.shift, .capsLock]) == .command, let action = Self.editAction(event.charactersIgnoringModifiers ?? "", shift: flags.contains(.shift)) {
            sendEdit(action)
            return true
        }
        rawKey(event, .down)
        return true
    }

    static func editAction(_ key: String, shift: Bool) -> String? {
        switch key.lowercased() {
        case "c": "copy:"
        case "x": "cut:"
        case "v": "paste:"
        case "a": "selectAll:"
        case "z": shift ? "redo:" : "undo:"
        default: nil
        }
    }

    private func rawKey(_ event: NSEvent, _ kind: RemoteLayerMessage.KeyKind) {
        let characters = kind == .flagsChanged ? "" : (event.characters ?? "")
        let unmodified = kind == .flagsChanged ? "" : (event.charactersIgnoringModifiers ?? "")
        session?.send { seq in
            .key(.init(seq: seq, kind: kind, keyCode: event.keyCode, characters: characters, charactersIgnoringModifiers: unmodified,
                       modifiers: event.modifierFlags.rawValue, isRepeat: kind == .flagsChanged ? false : event.isARepeat))
        }
    }

    // MARK: Edit menu

    public func sendEdit(_ action: String) {
        session?.send { .edit(.init(seq: $0, action: action)) }
    }

    @objc public func copy(_ sender: Any?) { sendEdit("copy:") }
    @objc public func cut(_ sender: Any?) { sendEdit("cut:") }
    @objc public func paste(_ sender: Any?) { sendEdit("paste:") }
    @objc public override func selectAll(_ sender: Any?) { sendEdit("selectAll:") }
    @objc public func undo(_ sender: Any?) { sendEdit("undo:") }
    @objc public func redo(_ sender: Any?) { sendEdit("redo:") }
    @objc public func delete(_ sender: Any?) { sendEdit("delete:") }

    // MARK: Drag and drop

    private func dragItems(_ sender: any NSDraggingInfo) -> [RemoteLayerMessage.DragItem] {
        guard let item = sender.draggingPasteboard.pasteboardItems?.first else { return [] }
        var items: [RemoteLayerMessage.DragItem] = []
        var bytes = 0
        for type in item.types {
            if let string = item.string(forType: type), type != .png, type != .tiff, type != .pdf {
                items.append(.init(type: type.rawValue, string: string))
                bytes += string.utf8.count
            } else if let data = item.data(forType: type), bytes + data.count < 4 * 1024 * 1024 {
                // Images and other data under the protocol's line limit; a bigger one goes as its file URL only.
                items.append(.init(type: type.rawValue, base64: data.base64EncodedString()))
                bytes += data.count * 4 / 3
            }
        }
        return items
    }

    private func drag(_ sender: any NSDraggingInfo, _ phase: RemoteLayerMessage.DragPhase) {
        let local = convert(sender.draggingLocation, from: nil)
        let point = NSPoint(x: local.x, y: bounds.height - local.y)
        let items = phase == .enter || phase == .drop ? dragItems(sender) : []
        session?.send { seq in
            .drag(.init(seq: seq, phase: phase, x: point.x, y: point.y, operations: sender.draggingSourceOperationMask.rawValue, items: items))
        }
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard contextID != 0 else { return [] }
        // The helper answers asynchronously; until its first reply, offer a copy, the operation most drops take.
        dragOperation = sender.draggingSourceOperationMask.contains(.copy) ? .copy : sender.draggingSourceOperationMask
        drag(sender, .enter)
        return dragOperation
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard contextID != 0 else { return [] }
        drag(sender, .update)
        return dragOperation
    }

    public override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        guard let sender, contextID != 0 else { return }
        drag(sender, .exit)
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard contextID != 0, !dragOperation.isEmpty else { return false }
        drag(sender, .drop)
        return true
    }

    func dragReply(_ reply: RemoteLayerMessage.DragReply) {
        dragOperation = NSDragOperation(rawValue: reply.operation)
    }
}

// MARK: - Text input (the input method runs in cmux; the helper gets its results)

extension RemoteLayerPaneView: @preconcurrency NSTextInputClient {
    public func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedText = NSAttributedString()
        session?.send { seq in
            .text(.init(seq: seq, op: .insert, text: text, replacementLocation: replacementRange.location, replacementLength: replacementRange.length))
        }
    }

    public override func doCommand(by selector: Selector) {
        let name = NSStringFromSelector(selector)
        session?.send { .text(.init(seq: $0, op: .command, command: name)) }
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
        markedSelection = selectedRange
        let text = markedText.string
        session?.send { seq in
            .text(.init(seq: seq, op: .mark, text: text, selectedLocation: selectedRange.location, selectedLength: selectedRange.length,
                        replacementLocation: replacementRange.location, replacementLength: replacementRange.length))
        }
    }

    public func unmarkText() {
        guard hasMarkedText() else { return }
        markedText = NSAttributedString()
        session?.send { .text(.init(seq: $0, op: .unmark)) }
    }

    public func selectedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: markedSelection.location, length: markedSelection.length) : NSRange(location: 0, length: 0)
    }

    public func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0)
    }

    public func hasMarkedText() -> Bool { markedText.length > 0 }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), range.location != NSNotFound, NSMaxRange(range) <= markedText.length else { return nil }
        actualRange?.pointee = range
        return markedText.attributedSubstring(from: range)
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle, .underlineColor] }

    /// The helper's caret, on screen: where the input method puts its candidate window.
    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let caret = NSRect(x: textState.caretX, y: bounds.height - textState.caretY - max(textState.caretHeight, 16),
                           width: max(textState.caretWidth, 1), height: max(textState.caretHeight, 16))
        guard let window else { return .zero }
        return window.convertToScreen(convert(caret, to: nil))
    }

    public func characterIndex(for point: NSPoint) -> Int { NSNotFound }
}
