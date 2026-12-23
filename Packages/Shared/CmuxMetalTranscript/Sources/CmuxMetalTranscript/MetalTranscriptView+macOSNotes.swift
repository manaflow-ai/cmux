#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore

/// What the reader did with a comment on a reply's words.
public enum TranscriptNoteEvent {
    /// The button on selected words: a comment goes on these. `text`: what a copy of them writes.
    case add(NotableWords, text: String)
    /// A comment's mark.
    case open(String)
    /// A press on the transcript, on nothing of a comment's (`item`: where) or on a mark (`mark`), before it does anything else: an
    /// editor open beside it may close.
    case pressed(item: String?, mark: String?)
}

/// The pointer on what stands over the words for their comments. It takes the press from what is under it, and leaves the selection
/// and the keyboard as they are.
extension MetalTranscriptNSView {
    /// Whether a press at `point` is for a comment.
    func takesPress(at point: CGPoint) -> Bool {
        let target = surface.notes.target(at: point)
        pressedNote = target
        switch target {
        case .mark(let id): onNote?(.pressed(item: nil, mark: id))
        case .button: break
        case nil: onNote?(.pressed(item: surface.viewport.item(at: point).map { surface.document.items[$0].id }, mark: nil))
        }
        return target != nil
    }

    /// Runs what `target` is for.
    func press(_ target: NoteTarget) {
        switch target {
        case .mark(let id): onNote?(.open(id))
        case .button:
            guard let words = surface.notes.offers(surface.selection), let copied = surface.selectionClipboard?.plain else { return }
            let text = copied.trimmingCharacters(in: .whitespacesAndNewlines)
            surface.selection = nil
            setNeedsRedraw()
            onNote?(.add(words, text: text))
        }
    }

    /// The pointer is at `point`: whether that is on something of a comment's, which hides what is under it from the pointer.
    @discardableResult
    func hoverNote(at point: CGPoint?) -> Bool {
        surface.notes.still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let target = point.flatMap(surface.notes.target(at:))
        guard target != surface.notes.hovered else { return target != nil }
        surface.notes.hovered = target
        if target != nil {
            surface.hoveredControl = nil
            hover(at: nil)
        }
        setNeedsRedraw()
        return target != nil
    }

    public func setNotes(_ notes: [TranscriptNote], button: String) { surface.setNotes(notes, button: button); setNeedsRedraw() }

    /// ``TranscriptSurface/showNote(_:inItem:flash:now:)``.
    public func showNote(_ words: Range<Int>, inItem items: [String], flash: Bool) {
        if surface.showNote(words, inItem: items, flash: flash) { setNeedsRedraw() }
    }
}
#endif
