import CmuxMetalTranscriptCore
import CoreGraphics
import QuartzCore

/// Keys in the transcript: what they scroll and select.
extension TranscriptSurface {
    /// Scrolls by `way` for a key: the box the last click was in while it has more that way, else the transcript, in a glide
    /// (`still`: at once), as Chromium scrolls what was clicked.
    public func scroll(byKey way: Double, still: Bool) {
        lastScroll = CACurrentMediaTime()
        needsDraw = true
        if let block = caret?.focus.block, block < document.blockCount, let box = viewport.boxEdges(ofBlock: block),
           viewport.scrollBox(box.key, by: way) { return }
        viewport.glide(by: way, still: still)
    }

    /// Moves the end of the selection by `step`, from the last click's caret when nothing is selected, and brings it into view.
    /// False with neither.
    public func stepSelection(_ step: TranscriptSelectionStep, forward: Bool) -> Bool {
        guard let from = selection ?? caret else { return false }
        // A selection made with the mouse has no direction on a Mac: its end that way moves (Chromium's Mac editing behaviour).
        let keyed = stepped.map { $0.selection.anchor == from.anchor && $0.selection.focus == from.focus } ?? false
        let anchor = keyed ? from.anchor : forward ? from.lower : from.upper
        var x = keyed ? stepped?.x : nil
        let focus = document.moved(keyed ? from.focus : forward ? from.upper : from.lower, by: step, forward: forward, x: &x)
        let next = TranscriptSelection(anchor: anchor, focus: focus)
        stepped = (next, x)
        selection = next.isEmpty ? nil : next
        if next.isEmpty { caret = next }
        show(focus)
        return true
    }

    private func show(_ place: TranscriptPosition) {
        guard place.block < document.blockCount else { return }
        let laid = document.laidBlock(place.block).block, top = document.top(of: place.block)
        guard let line = laid.line(of: place.index) else { return }
        let above = top + Double(line.top), below = top + Double(line.bottom)
        if above < viewport.offset {
            setOffset(above, byReader: true)
        } else if below > viewport.offset + viewport.height {
            setOffset(below - viewport.height, byReader: true)
        }
    }
}
