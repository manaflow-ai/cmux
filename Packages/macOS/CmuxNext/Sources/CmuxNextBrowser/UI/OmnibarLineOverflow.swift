import CoreGraphics

/// Where the line the omnibar edits lies in its field, along x in the field's coordinates: what of an address longer
/// than the field is hidden past each end of the field's text box. The field editor (`OmnibarFieldEditor`) fades a
/// hidden end out, as the resting address fades (`EditorAlignedTextFieldCell.overflowFadeWidth`), and keeps the caret
/// clear of a fade (Lucas 2026-12-05: "blur the ends" of an address cut hard at both ends of the tab row's field).
struct OmnibarLineOverflow: Equatable {
    /// The field's text box (its title rect), where the resting address draws.
    var box: ClosedRange<CGFloat>
    /// The text container's origin: on the box's start when the line shows from its start.
    var lineStart: CGFloat
    /// The glyphs' span, the line padding left out.
    var ink: ClosedRange<CGFloat>
    /// The width a hidden end fades over. Zero: no fade.
    var fade: CGFloat

    /// How far the line is scrolled from its start.
    var scrolled: CGFloat { max(0, box.lowerBound - lineStart) }
    /// The ink hidden before the box.
    var hiddenLeading: CGFloat { max(0, box.lowerBound - ink.lowerBound) }
    /// The ink hidden after the box.
    var hiddenTrailing: CGFloat { max(0, ink.upperBound - box.upperBound) }

    /// One stop of the fade's mask: `location` from 0 to 1 across the clip, `alpha` what shows there.
    struct Stop: Equatable {
        var location: CGFloat
        var alpha: CGFloat
    }

    /// The mask over a clip that starts at `clipMinX` and is `clipWidth` wide; nil when no end is hidden. An end with
    /// hidden ink shows nothing past the box and fades in over `fade`, or over the hidden width when that is less, so
    /// the fade closes as the line's end comes into the box. A line shown from its start fades over the whole `fade`,
    /// as the resting address does: focus moves no pixel of it. An end with nothing hidden shows the whole clip: the
    /// caret after the last letter stands past the ink, in the clip's margin.
    func fadeStops(clipMinX: CGFloat, clipWidth: CGFloat) -> [Stop]? {
        guard fade > 0, clipWidth > 0, hiddenLeading > 0 || hiddenTrailing > 0 else { return nil }
        func location(_ x: CGFloat) -> CGFloat { min(1, max(0, (x - clipMinX) / clipWidth)) }
        let width = box.upperBound - box.lowerBound
        var leadingRamp = min(fade, hiddenLeading)
        var trailingRamp = hiddenTrailing > 0 ? (scrolled == 0 ? fade : min(fade, hiddenTrailing)) : 0
        // A box narrower than its two fades shares itself between them.
        if leadingRamp + trailingRamp > width {
            let share = width / (leadingRamp + trailingRamp)
            (leadingRamp, trailingRamp) = (leadingRamp * share, trailingRamp * share)
        }
        let leading: CGFloat = hiddenLeading > 0 ? 0 : 1, trailing: CGFloat = hiddenTrailing > 0 ? 0 : 1
        return [
            Stop(location: 0, alpha: leading),
            Stop(location: location(box.lowerBound), alpha: leading),
            Stop(location: location(box.lowerBound + leadingRamp), alpha: 1),
            Stop(location: location(box.upperBound - trailingRamp), alpha: 1),
            Stop(location: location(box.upperBound), alpha: trailing),
            Stop(location: 1, alpha: trailing),
        ]
    }

    /// How far to move the line left (negative: right) so a caret at `caret` stands clear of a fading end: a caret
    /// inside a fade would fade with it. Never past the line's start or end; in whole pixels of `scale`, rounded so
    /// the line's end comes whole into the box. In a box narrower than two fades the caret keeps to its middle.
    func shift(clearing caret: CGFloat, scale: CGFloat) -> CGFloat {
        guard fade > 0, scale > 0 else { return 0 }
        func up(_ value: CGFloat) -> CGFloat { (value * scale).rounded(.up) / scale }
        let room = min(fade, (box.upperBound - box.lowerBound) / 2)
        if hiddenTrailing > 0, caret > box.upperBound - room { return up(min(caret - (box.upperBound - room), hiddenTrailing)) }
        if hiddenLeading > 0, caret < box.lowerBound + room { return -min(up(box.lowerBound + room - caret), scrolled) }
        return 0
    }
}
