import Foundation

/// Where the Feed's list rests while a row's reply field has the keyboard (Aziz's recording,
/// 2026-11-28: Reply scrolled the row to the list's bottom before the keyboard rose, and the
/// keyboard then covered the field). Pure geometry in the list's content coordinates; the list
/// (`FeedListController`) reads the frames and applies the result in the keyboard's animation.
enum FeedReplyReveal {
    /// Clear room between the reply field and the keyboard's top (and the bars above it).
    static let gap: CGFloat = 12

    /// The list's offset that shows `field` whole between `visibleTop` (under the bars) and `gap` above
    /// `keyboardTop`, moving as little as it can: `offset` itself when the field already shows there.
    /// A field taller than the room keeps its top in view. The result stays in `minOffset...maxOffset`.
    static func offset(field: CGRect, offset: CGFloat, visibleTop: CGFloat, keyboardTop: CGFloat,
                       minOffset: CGFloat, maxOffset: CGFloat) -> CGFloat {
        let top = visibleTop + gap
        let bottom = keyboardTop - gap
        let shift: CGFloat
        if field.maxY > bottom {
            // Up by what the keyboard covers, never past the field's top reaching the bars (a field
            // taller than the room: down until its top shows).
            shift = min(field.maxY - bottom, field.minY - top)
        } else if field.minY < top {
            // Down until its top shows, never past its bottom reaching the keyboard.
            shift = min(0, max(field.minY - top, field.maxY - bottom))
        } else {
            shift = 0
        }
        guard shift != 0 else { return offset }
        return min(max(offset + shift, minOffset), max(minOffset, maxOffset))
    }

    /// The list's own bottom inset. With the keyboard up: what it covers of the list beyond the
    /// system's inset (the bars, or the keyboard's safe area when the host already gives it), so the
    /// list's end can scroll above it; the New Task room is not added, its button being behind the
    /// keyboard. With no keyboard: the New Task room.
    static func bottomInset(keyboardUp: Bool, covered: CGFloat, systemInset: CGFloat, room: CGFloat) -> CGFloat {
        keyboardUp ? max(0, covered - systemInset) : room
    }
}
