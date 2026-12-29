import AppKit
import CmuxTerminal
import GhosttyKit

extension GhosttyNSView {
    // MARK: - Accessibility

    /// Expose the terminal surface as an editable accessibility element.
    /// Voice input tools frequently target AX text areas for text insertion.
    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .textArea
    }

    override func accessibilityHelp() -> String? {
        "Terminal content area"
    }

    /// The active screen's text. Dictation tools compare this before and
    /// after an insertion to confirm the text landed.
    override func accessibilityValue() -> Any? {
        accessibilityTextValue()
    }

    override func accessibilityNumberOfCharacters() -> Int {
        (accessibilityTextValue() as NSString).length
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        NSRange(location: 0, length: accessibilityNumberOfCharacters())
    }

    override func accessibilityLine(for index: Int) -> Int {
        let content = accessibilityTextValue() as NSString
        let end = min(max(index, 0), content.length)
        var line = 0
        for offset in 0..<end where content.character(at: offset) == 0x0A {
            line += 1
        }
        return line
    }

    override func accessibilityString(for range: NSRange) -> String? {
        let content = accessibilityTextValue() as NSString
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length >= 0,
              NSMaxRange(range) <= content.length else { return nil }
        return content.substring(with: range)
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let content = Self.accessibilityCommittedString(value) else { return }
        let inject = {
            // Diff against what clients recently read, on the main thread
            // where the snapshot lives.
            let inserted = self.terminalAccessibilityText.insertedText(settingValue: content)
            self.insertAccessibilityCommittedText(inserted)
        }
        if Thread.isMainThread {
            inject()
        } else {
            DispatchQueue.main.async(execute: inject)
        }
    }

    /// Clients that insert at the caret set the selected text instead of the
    /// whole value. A terminal only accepts input at its cursor, so the text
    /// is committed there, the same as `setAccessibilityValue(_:)`.
    override func setAccessibilitySelectedText(_ text: String?) {
        guard let text else { return }
        let inject = {
            self.insertAccessibilityCommittedText(text)
        }
        if Thread.isMainThread {
            inject()
        } else {
            DispatchQueue.main.async(execute: inject)
        }
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(setAccessibilityValue(_:)), #selector(setAccessibilitySelectedText(_:)):
            return true
        default:
            return super.isAccessibilitySelectorAllowed(selector)
        }
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        selectedRange()
    }

    override func accessibilitySelectedText() -> String? {
        guard let snapshot = readSelectionSnapshot() else { return nil }
        return snapshot.string.isEmpty ? nil : snapshot.string
    }

    private func accessibilityTextValue() -> String {
        terminalAccessibilityText.value {
            terminalSurface?.readText(region: .active)
        }
    }

    private static func accessibilityCommittedString(_ value: Any?) -> String? {
        switch value {
        case let v as NSAttributedString:
            return v.string
        case let v as String:
            return v
        default:
            return nil
        }
    }

    /// A consumed binding can handle a key without sending its text. Ghostty
    /// always consumes all/global bindings, including ones marked unconsumed.
    func sendBoundAccessibilityInput(
        _ flags: ghostty_binding_flags_e,
        text: String?,
        sendKey: () -> Bool
    ) -> Bool {
        let acrossSurfaces = flags.rawValue & (GHOSTTY_BINDING_FLAGS_ALL.rawValue | GHOSTTY_BINDING_FLAGS_GLOBAL.rawValue) != 0
        let consumed = flags.rawValue & GHOSTTY_BINDING_FLAGS_CONSUMED.rawValue != 0
        // A performable shortcut can decline and type the key instead. Both
        // outcomes return true, so deliver printable dictation as literal input.
        if !acrossSurfaces, consumed, flags.rawValue & GHOSTTY_BINDING_FLAGS_PERFORMABLE.rawValue != 0,
           let text, text.rangeOfCharacter(from: .controlCharacters) == nil {
            return terminalSurface?.sendInput(text) == true
        }
        return sendKey() && !acrossSurfaces && !consumed
    }

    /// Commits text from an accessibility client into the terminal.
    ///
    /// Single-line text keeps typed-input semantics, including a trailing
    /// newline sent as Return, so autosuggestions and a dictation tool's
    /// "press enter" keep working. Text with a line break before its end goes
    /// through the paste path instead, so a bracketed-paste-aware shell or
    /// agent receives one multi-line block rather than running each line as
    /// its own command. A trailing newline after that block still submits.
    private func insertAccessibilityCommittedText(_ content: String) {
        guard !content.isEmpty else { return }

#if DEBUG
        cmuxDebugLog("ime.ax.insert len=\(content.count)")
#endif

        let (body, lineBreaks) = TerminalAccessibilityText.splitTrailingLineBreaks(content)
        // A cold surface queues the paste but can send the Return at once, so
        // multi-line text takes the paste path only on a live runtime.
        let multiline = TerminalAccessibilityText.containsLineBreak(body) && terminalSurface?.hasLiveSurface == true
        let paste = multiline ? TerminalAccessibilityText.pastePayload(Self.sanitizeExternalCommittedText(body)) : nil
        let typed = multiline ? lineBreaks : Self.sanitizeExternalCommittedText(content)
        // The clipboard still holds the original words, including any bytes
        // removed before the terminal receives the paste and trailing Return.
        terminalAccessibilityText.insert(
            content, normalized: (paste ?? "") + typed,
            on: TerminalClipboardRequestSurfaceIdentity(terminalSurface: terminalSurface),
            for: self,
            send: { insertion in
                if let paste {
                    unmarkText()
                    if !paste.isEmpty { pasteAccessibilityPayload(paste, insertion: insertion) }
                }
                if !multiline || !typed.isEmpty {
                    withExternalCommittedText {
                        insertText(typed, replacementRange: NSRange(location: NSNotFound, length: 0), insertion: insertion)
                    }
                }
            },
            onComplete: { [weak self] in self?.releaseAccessibilityValueChangedFrameDemand() }
        )
        retainAccessibilityValueChangedFrameDemand()
    }

    private func pasteAccessibilityPayload(_ payload: String, insertion: TerminalAccessibilityText.Insertion?) {
        // Keep the receipt with the queued input. A discarded or rejected
        // write must leave the client's fallback intact.
        if deferRuntimeInputDuringClipboardRead(
            estimatedBytes: payload.utf8.count,
            replay: { [weak self] in self?.pasteAccessibilityPayload(payload, insertion: insertion) }
        ) { return }
        if terminalSurface?.sendTextResult(payload) == .sent {
            insertion?.accept(payload)
        }
    }
}
