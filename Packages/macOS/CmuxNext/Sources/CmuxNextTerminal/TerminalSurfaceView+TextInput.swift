public import AppKit
import GhosttyNextKit

// IME and marked text, exactly as upstream Ghostty's SurfaceView
// (ghostty-next macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift,
// NSTextInputClient extension; cx-dd5b4 DESIGN.md rule T1). Preedit goes to
// `ghostty_surface_preedit`, the candidate window is placed from
// `ghostty_surface_ime_point`, and all committed text is a key event with the
// text and no physical key, never a paste (upstream #13817).
extension TerminalSurfaceView: NSTextInputClient {
    public func hasMarkedText() -> Bool {
        markedText.length > 0
    }

    // The empty answers are upstream's (NSRange(), not NSNotFound): input
    // methods are tuned against them.
    public func markedRange() -> NSRange {
        markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange()
    }

    // While composing, the caret is the input method's own, inside the marked
    // text. Answering (0,0), or a terminal selection's range, gave Korean 2-Set
    // a caret and document that did not hold its open syllable: it committed
    // 녀 and started a new syllable with the final ㅇ (안녕 typed, 안녀ㅇ
    // sent). Zhuyin's candidates need the same (cmux-classic #3574). With no
    // composition the selection answers, for dictation and Quick Look.
    public func selectedRange() -> NSRange {
        if markedText.length > 0 { return markedSelection }
        return TerminalSelection.read(surface)?.range ?? NSRange()
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let attributed as NSAttributedString:
            markedText = NSMutableAttributedString(attributedString: attributed)
        case let plain as String:
            markedText = NSMutableAttributedString(string: plain)
        default:
            return
        }
        markedSelection = Self.clamped(selectedRange, to: markedText.length) ?? NSRange(location: markedText.length, length: 0)
        // Outside keyDown (for example switching layouts mid-composition)
        // the preedit must update now; inside keyDown it syncs afterwards.
        if keyTextAccumulator == nil {
            syncPreedit()
        }
    }

    public func unmarkText() {
        guard markedText.length > 0 else { return }
        markedText.mutableString.setString("")
        syncPreedit()
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        // The marked text is the document an input method sees while it
        // composes (see selectedRange).
        if markedText.length > 0 {
            guard range.length > 0, let clamped = Self.clamped(range, to: markedText.length), clamped.length > 0 else { return nil }
            actualRange?.pointee = clamped
            return markedText.attributedSubstring(from: clamped)
        }
        guard let surface, range.length > 0, let selection = TerminalSelection.read(surface) else { return nil }
        var attributes: [NSAttributedString.Key: Any] = [:]
        if let fontPointer = ghostty_surface_quicklook_font(surface) {
            // Ghostty returns a +1 CTFont.
            let font = Unmanaged<CTFont>.fromOpaque(fontPointer).takeRetainedValue()
            attributes[.font] = font
        }
        return NSAttributedString(string: selection.text, attributes: attributes)
    }

    public func characterIndex(for point: NSPoint) -> Int {
        0
    }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface else { return .zero }
        let cell = cellPointSize
        var x: Double = 0
        var y: Double = 0
        var width = Double(cell.width)
        var height = Double(cell.height)
        // Quick Look asks for the selection, not the cursor.
        var usedSelection = false
        if markedText.length == 0, range.length > 0, range != selectedRange(), let selection = TerminalSelection.read(surface) {
            (x, y, usedSelection) = (selection.topLeft.x - 2, selection.topLeft.y + 2, true)
        }
        if !usedSelection {
            ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        }
        // While composing, ime_point is already where the preedit is drawn;
        // a caret offset in the marked text (UTF-16, not cells) would move it.
        if range.length == 0, width > 0, markedText.length == 0 {
            // A zero-width rect places the dictation indicator at the caret.
            width = 0
            x += Double(cell.width) * Double(range.location)
        }
        // Ghostty reports a top-left origin in points.
        let viewRect = NSRect(x: x, y: bounds.height - y, width: width, height: max(height, Double(cell.height)))
        let windowRect = convert(viewRect, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }

    /// The terminal cursor's cell in this view's coordinates (the rect the IME candidate window is
    /// placed at, `ghostty_surface_ime_point`), or nil with no surface. Host effects anchor at it
    /// (`effect.sparks`, EffectAppOps).
    public var cursorRect: NSRect? {
        guard let surface else { return nil }
        let cell = cellPointSize
        var x: Double = 0
        var y: Double = 0
        var width = Double(cell.width)
        var height = Double(cell.height)
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        // Ghostty reports a top-left origin in points.
        return NSRect(x: x, y: bounds.height - y, width: max(width, Double(cell.width)), height: max(height, Double(cell.height)))
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        // Upstream: only text that comes with an event (a key, a click on a
        // candidate, the emoji picker, dictation).
        guard surface != nil, NSApp.currentEvent != nil else { return }
        let text: String
        switch string {
        case let attributed as NSAttributedString:
            text = attributed.string
        case let plain as NSString:
            // NSString, not String: bridging to String would turn a lone
            // surrogate into U+FFFD before it could be joined.
            text = joiningSurrogates(plain)
        default:
            return
        }
        // insertText ends any preedit.
        unmarkText()

        if keyTextAccumulator != nil {
            keyTextAccumulator?.append(text)
            return
        }
        // Outside keyDown: an IME commit on a click or focus change, the emoji
        // picker, dictation. Typed input, never a paste (upstream #13817).
        guard !text.isEmpty else { return }
        sendCommittedText(text, action: GHOSTTY_ACTION_PRESS)
    }

    /// `range` limited to `0..<length`, or nil when it has no location.
    static func clamped(_ range: NSRange, to length: Int) -> NSRange? {
        guard range.location != NSNotFound else { return nil }
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    /// UnicodeHexInput inserts a pair as two calls; a lone trail is dropped as
    /// Terminal.app does (upstream #13737).
    private func joiningSurrogates(_ text: NSString) -> String {
        if text.length == 1, UTF16.isLeadSurrogate(text.character(at: 0)) {
            leadSurrogate = text.character(at: 0)
            return ""
        }
        if text.length == 1, UTF16.isTrailSurrogate(text.character(at: 0)) {
            defer { leadSurrogate = nil }
            guard let lead = leadSurrogate else { return "" }
            return String(decoding: [lead, text.character(at: 0)], as: UTF16.self)
        }
        leadSurrogate = nil
        return text as String
    }
}
