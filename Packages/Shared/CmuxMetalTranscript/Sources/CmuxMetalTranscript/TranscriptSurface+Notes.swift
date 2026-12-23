import CmuxMetalTranscriptCore
import CoreGraphics
import QuartzCore

extension TranscriptSurface {
    /// Takes the comments there are, and the words of the button that adds one to words just selected (none: no button).
    public func setNotes(_ list: [TranscriptNote], button: String) {
        if notes.set(list, button: button) { needsDraw = true }
    }

    /// Brings units `words` of the item with one of the names `items` to the middle of the view at once, and washes them for a moment when they are to `flash`
    /// (webviews `revealAnnotation`, `flashAnnotation`). Whether they are there.
    @discardableResult
    public func showNote(_ words: Range<Int>, inItem items: [String], flash: Bool, now: Double = CACurrentMediaTime()) -> Bool {
        guard let item = document.items.firstIndex(where: { items.contains($0.id) }), let selection = document.selection(of: words, ofItem: item) else { return false }
        if flash { notes.flash(words, inItem: items, until: now + 1.2) }
        viewport.centre(selection)
        needsDraw = true
        return true
    }

    /// The buttons the last frame drew for comments, with what VoiceOver reads for each.
    var noteButtons: [(target: NoteTarget, label: String, frame: CGRect)] {
        var buttons: [(target: NoteTarget, label: String, frame: CGRect)] = []
        for one in notes.shown {
            guard let target = one.target else { continue }
            let label = if case .mark(let id) = target { notes.notes.first { $0.id == id }?.label ?? "" } else { notes.button }
            buttons.append((target, label, one.frame))
        }
        return buttons
    }
}
