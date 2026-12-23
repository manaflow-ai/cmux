#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore

/// A key the transcript takes itself once a click gave it the keyboard, as Chromium takes it for a page: those that scroll,
/// and Shift with one to select. nil for the host's (``MetalTranscriptNSView/onKey``), Space among them: it is typed.
enum TranscriptKey {
    case scroll(Double), page(Double), start, end
    case select(TranscriptSelectionStep, forward: Bool)

    init?(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard !flags.contains(.control) else { return nil }
        let command = flags.contains(.command), option = flags.contains(.option), shift = flags.contains(.shift)
        guard !(command && option) else { return nil }
        switch event.keyCode {
        case 123 where shift, 124 where shift:
            self = .select(command ? .lineEdge : option ? .word : .character, forward: event.keyCode == 124)
        case 125, 126:
            let down = event.keyCode == 125
            if shift {
                self = .select(command ? .end : option ? .paragraph : .line, forward: down)
            } else {
                self = command ? (down ? .end : .start) : option ? .page(down ? 1 : -1) : .scroll(down ? 1 : -1)
            }
        case 115, 119:
            let end = event.keyCode == 119
            self = shift ? .select(.end, forward: end) : end ? .end : .start
        case 116 where !shift: self = .page(-1)
        case 121 where !shift: self = .page(1)
        default: return nil
        }
    }
}

extension MetalTranscriptNSView {
    /// How far an arrow key scrolls, and the least of the last page Page Down keeps in view (Chromium's, on a Mac).
    static let keyLine = 40.0, keyOverlap = 40.0

    override public func keyDown(with event: NSEvent) {
        dismissTip()
        if let key = TranscriptKey(event), take(key) { return }
        if onKey?(event) == true { return }
        // A key a page has no use for makes no sound.
        guard !event.modifierFlags.isDisjoint(with: [.command, .control]) else { return }
        super.keyDown(with: event)
    }

    private func take(_ key: TranscriptKey) -> Bool {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, height = surface.viewport.height
        switch key {
        case .scroll(let way): surface.scroll(byKey: way * Self.keyLine, still: still)
        case .page(let way): surface.scroll(byKey: way * max(1, height * 0.875, height - Self.keyOverlap), still: still)
        case .start: surface.scroll(byKey: -surface.viewport.offset, still: still)
        case .end: rideToEnd()
        case .select(let step, let forward):
            guard surface.stepSelection(step, forward: forward) else { return false }
            surface.selectionRests = true
        }
        setNeedsRedraw()
        return true
    }

    // MARK: Paste

    @objc public func paste(_ sender: Any?) { onPaste?(#selector(NSText.paste(_:)), sender) }
    @objc public func pasteAsPlainText(_ sender: Any?) { onPaste?(#selector(NSTextView.pasteAsPlainText(_:)), sender) }
    @objc public func pasteAsRichText(_ sender: Any?) { onPaste?(#selector(NSTextView.pasteAsRichText(_:)), sender) }
}
#endif
