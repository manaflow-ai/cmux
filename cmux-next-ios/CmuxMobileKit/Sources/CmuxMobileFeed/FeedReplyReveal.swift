#if canImport(CoreGraphics)
import CoreGraphics
#endif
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

    /// The line the field rests `gap` above (`offset`'s `keyboardTop`), in the list's content coordinates.
    /// A docked keyboard: its top, or the list's bottom less the host's inset (`systemInset`: the bars, or
    /// the keyboard's safe area) when the host already ends the list at the keyboard. No docked keyboard
    /// (a hardware keyboard, a floating one): the list's visible bottom, above the host's inset and the
    /// list's own (`ownInset`, the New Task room), so the field still comes into view.
    static func limit(keyboardTop: CGFloat?, listBottom: CGFloat, systemInset: CGFloat, ownInset: CGFloat) -> CGFloat {
        guard let keyboardTop else { return listBottom - systemInset - ownInset }
        return min(keyboardTop, listBottom - systemInset)
    }

    /// Where the list goes so a reply field shows (`offset` toward `limit`), or nil when it stays. It moves
    /// for a docked keyboard over the list (`keyboardTop`), or, once a keyboard frame since Reply said none
    /// is docked (`docked == false`: a hardware keyboard, a floating one), for the field that has the
    /// keyboard (`focused`). Before the keyboard's first frame (`docked == nil`) nothing moves: the field
    /// takes the keyboard before that frame comes, and a move then came ahead of the keyboard's own.
    static func target(field: CGRect, offset: CGFloat, visibleTop: CGFloat, keyboardTop: CGFloat?, docked: Bool?, focused: Bool,
                       listBottom: CGFloat, systemInset: CGFloat, ownInset: CGFloat, minOffset: CGFloat, maxOffset: CGFloat) -> CGFloat? {
        guard keyboardTop != nil || (docked == false && focused) else { return nil }
        let line = limit(keyboardTop: keyboardTop, listBottom: listBottom, systemInset: systemInset, ownInset: ownInset)
        let y = self.offset(field: field, offset: offset, visibleTop: visibleTop, keyboardTop: line, minOffset: minOffset, maxOffset: maxOffset)
        return abs(y - offset) > 0.25 ? y : nil
    }

    /// The list's own bottom inset. With the keyboard up: what it covers of the list beyond the
    /// system's inset (the bars, or the keyboard's safe area when the host already gives it), so the
    /// list's end can scroll above it; the New Task room is not added, its button being behind the
    /// keyboard. With no keyboard: the New Task room.
    static func bottomInset(keyboardUp: Bool, covered: CGFloat, systemInset: CGFloat, room: CGFloat) -> CGFloat {
        keyboardUp ? max(0, covered - systemInset) : room
    }
}

/// The reply a keyboard frame shows (`FeedListController.keyboardWillChangeFrame`): the field that has the
/// keyboard and, for a docked keyboard, the row whose Reply just asked for it (its field may not have the
/// keyboard yet by the first frame). That ask lasts until one keyboard frame or the end of the row's table
/// update, whichever comes first (a keyboard already up, another row's, posts no frame), and counts only
/// while the row's reply is open: a later keyboard, another field's or one after the reply closed, never
/// moves the list back to the row.
struct FeedReplyAsk {
    private(set) var row: String?
    /// The row whose Reply opened its field in a table update that has not ended: its field shows when the
    /// update ends, not before (the end puts back the offset the update began with).
    private(set) var updating: String?

    /// Reply opened row `id`'s field; nil: a reply closed.
    mutating func ask(_ id: String?) {
        row = id
        updating = id
    }

    /// Row `id`'s table update ended: the keyboard's first frame has come by now, if one comes.
    mutating func updateEnded(_ id: String) {
        if row == id { row = nil }
        if updating == id { updating = nil }
    }

    /// A keyboard frame (`docked`: it covers the list): the reply whose field it shows, `focused` (the field
    /// that has the keyboard) first. It uses up the ask. `open`: whether a row's reply is still open.
    mutating func keyboardFrame(docked: Bool, focused: String?, open: (String) -> Bool) -> String? {
        defer { row = nil }
        guard docked else { return focused }
        return focused ?? row.flatMap { open($0) ? $0 : nil }
    }
}
