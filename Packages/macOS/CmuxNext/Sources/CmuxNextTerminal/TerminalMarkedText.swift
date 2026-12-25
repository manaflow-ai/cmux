import AppKit

/// The document an input method sees through the terminal's NSTextInputClient while it composes.
///
/// While marked text exists, the caret is the input method's own, inside the marked text, and the
/// substring it reads back is the marked text. Answering (0,0) and nil, or a terminal selection's
/// range and text, gave Korean 2-Set a caret and document that did not hold its open syllable: it
/// committed 녀 and started a new syllable with the final ㅇ (안녕 typed, 안녀ㅇ sent). Zhuyin's
/// candidates need the same (cmux-classic https://github.com/manaflow-ai/cmux/pull/3574). With no
/// composition the terminal selection answers, for dictation and Quick Look.
enum TerminalMarkedText {
    /// The caret an input method gave `setMarkedText`, inside `marked`; its end when it gave none.
    static func caret(_ selectedRange: NSRange, in marked: NSAttributedString) -> NSRange {
        clamped(selectedRange, to: marked.length) ?? NSRange(location: marked.length, length: 0)
    }

    /// `range` of `marked`, clamped to it; nil for an empty range.
    static func substring(_ range: NSRange, of marked: NSAttributedString, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.length > 0, let clamped = clamped(range, to: marked.length), clamped.length > 0 else { return nil }
        actualRange?.pointee = clamped
        return marked.attributedSubstring(from: clamped)
    }

    /// `range` limited to `0..<length`, or nil when it has no location.
    static func clamped(_ range: NSRange, to length: Int) -> NSRange? {
        guard range.location != NSNotFound else { return nil }
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }
}
