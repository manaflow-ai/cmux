public import AppKit

// The field editor, text field delegate and suggestion card surfaces of
// `AddressBarView`: each turns an AppKit callback into one `OmnibarInput`.
extension AddressBarView: OmnibarPopupSurface {
    /// Reverts uncommitted edits and closes the suggestion card, showing the
    /// current page's URL (Chromium `LocationBarView::Revert`).
    public func revert() {
        commitMarkedText()
        controller.send(.revert)
    }

    // MARK: Paste and Go

    func pastedText() -> String? {
        let string = NSPasteboard.general.string(forType: .string)
        let raw = string.flatMap { $0.isEmpty ? nil : $0 } ?? (NSURL(from: NSPasteboard.general)?.absoluteString ?? "")
        let text = OmnibarRules.sanitizedForPaste(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    func pasteAndGoTitle() -> String? {
        guard !isReadOnly, let text = pastedText(), let destination = resolver.destination(for: text) else { return nil }
        if case .search = destination { return Strings.pasteAndSearch }
        return Strings.pasteAndGo
    }

    func pasteAndGo() {
        guard !isReadOnly, let text = pastedText() else { return }
        commitMarkedText()
        controller.send(.pasteAndGo(text))
    }

    func configureSuggestionPanel() {
        panel.onPick = { [weak self] row, disposition in
            self?.commitMarkedText()
            self?.controller.send(.rowClick(row: row, disposition))
        }
        panel.onPreviewFavicon = { [weak self] in self?.chip.previewFavicon = $0 }
        panel.onHover = { [weak self] row, pointer in self?.controller.send(.rowHover(row: row, pointer: pointer)) }
    }

    func showRows(_ rows: [BrowserSuggestion], highlighted: Int?) {
        keptCard.end() // the rows are this tab's own
        guard let window else { return }
        panel.show(rows, highlighted: highlighted, at: self, upward: toolbarOpensUpward, pane: cardPane(in: window), in: window)
    }

    /// Keeps an open card flush under the bar (above it, with the toolbar at the bottom) after
    /// the chrome laid out again.
    func followLayout() {
        guard let window else { return }
        panel.follow(at: self, upward: toolbarOpensUpward, pane: cardPane(in: window), in: window)
    }

    /// The card is clipped to the browser pane (the chrome view), or to the surface an omnibar row
    /// sits on (`OmnibarToolbarView.cardClip`), else to the window.
    private func cardPane(in window: NSWindow) -> NSView {
        cardClipView ?? window.contentView ?? self
    }

    /// What the card is clipped to, when not the whole window.
    var cardClipView: NSView? {
        let chain = sequence(first: superview, next: { $0?.superview })
        if let row = chain.lazy.compactMap({ $0 as? OmnibarToolbarView }).first, let clip = row.shownCardClip { return clip }
        return chain.lazy.compactMap { $0 as? BrowserChromeView }.first.map { $0.cardClip ?? $0 }
    }

    func highlightRow(_ row: Int?) { panel.highlight(row) }

    /// A card kept over its tab's close stays where it is (`OmnibarKeptCard`); any other goes at once.
    func dismissRows() { if keptCard.isKept, panel.isVisible { panel.keep() } else { panel.dismiss() } }
}

extension AddressBarView: OmnibarFieldEditorSink {
    func fieldEditorDidChange(kind: OmnibarState.EditKind?) { observeField(kind: kind) }

    func fieldEditorKey(_ key: OmnibarInput.Key) -> Bool { admits(key) && controller.send(.key(key)) }

    func fieldEditorMouseDown(clickCount: Int, button: OmnibarInput.MouseButton, word: NSRange?) {
        controller.send(.fieldMouseDown(clickCount: clickCount, button: button, word: word))
    }

    func fieldEditorMouseDragged() { controller.send(.fieldMouseDragged) }

    func fieldEditorMouseUp() { controller.send(.fieldMouseUp) }

    func fieldEditorDrop(_ pasteboard: NSPasteboard) -> Bool { acceptDrop(from: pasteboard) }

    var copyContent: OmnibarCopy? { OmnibarReducer.copyContent(of: controller.state, resolver: resolver) }

    var canUndo: Bool { controller.state.hasFocus && !controller.state.undo.isEmpty }
    var canRedo: Bool { controller.state.hasFocus && !controller.state.redo.isEmpty }
}

extension AddressBarView: NSTextFieldDelegate {
    public func controlTextDidChange(_ notification: Notification) {
        observeField(kind: field.editor?.lastEditKind ?? .insert)
    }

    public func controlTextDidEndEditing(_ notification: Notification) {
        controller.send(.focusLost)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let send = { (key: OmnibarInput.Key) in self.admits(key) && self.controller.send(.key(key)) }
        return switch selector {
        case #selector(NSResponder.moveDown(_:)): send(.down)
        case #selector(NSResponder.moveUp(_:)): send(.up)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)):
            (NSApp.currentEvent?.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty ?? true) && send(.pageUp)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)):
            (NSApp.currentEvent?.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty ?? true) && send(.pageDown)
        case #selector(NSResponder.insertTab(_:)): send(.tab)
        case #selector(NSResponder.insertBacktab(_:)): send(.backTab)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)):
            send(.enter(.init(NSApp.currentEvent?.modifierFlags ?? [])))
        case #selector(NSResponder.cancelOperation(_:)): send(.escape)
        case #selector(NSResponder.selectAll(_:)): send(.selectAll)
        // The Home key (Shift-Home extends); Cmd-Left is a caret move.
        case #selector(NSResponder.scrollToBeginningOfDocument(_:)): send(.home(extend: false))
        case #selector(NSResponder.moveToBeginningOfDocumentAndModifySelection(_:)): send(.home(extend: true))
        // Backspace at the start leaves an extension keyword session.
        case #selector(NSResponder.deleteBackward(_:)): send(.backspaceAtStart)
        default: false
        }
    }
}
