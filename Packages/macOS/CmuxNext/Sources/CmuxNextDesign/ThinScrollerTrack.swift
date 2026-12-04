import CoreGraphics

/// A ``ThinScroller``'s knob slot and knob along its axis, measured from the top (a sideways
/// scroller's: from the leading end). The press and drag math is cmux-design-core's
/// `tokens.chrome_scroller_track` (tokens/chrome/small_looks.rs); this holds the facts it reads.
///
/// A drag keeps the point of the knob it grabbed under the pointer, so the knob moves with the
/// pointer point for point (``value(knobStart:)``), wherever the pointer goes across the bar.
struct ThinScrollerTrack: Equatable, Encodable {
    /// Where a press along the axis lands: the slot before the knob (above or left of it), the knob,
    /// or the slot after it.
    enum Part: String, Equatable, Decodable { case before, knob, after }

    var slotStart: CGFloat
    var slotLength: CGFloat
    var knobStart: CGFloat
    var knobLength: CGFloat

    /// How far the knob's start can move along the slot.
    var travel: CGFloat { ask().travel }

    /// The part at `position` along the axis.
    func part(at position: CGFloat) -> Part { ask(position: position).part ?? .after }

    /// The scroller value (0 at the top, 1 at the end) that puts the knob's start at `start`, clamped.
    func value(knobStart start: CGFloat) -> Double { ask(knobStart: start).value ?? 0 }

    /// The value that centers the knob on `position` (a press that jumps to the clicked spot).
    func value(centeredAt position: CGFloat) -> Double { ask(centeredAt: position).centered ?? 0 }

    private struct Ask: Encodable {
        var track: ThinScrollerTrack
        var position, knobStart, centeredAt: CGFloat?
    }

    private struct Reply: Decodable {
        var travel: CGFloat
        var part: Part?
        var value, centered: Double?
    }

    private func ask(position: CGFloat? = nil, knobStart start: CGFloat? = nil, centeredAt: CGFloat? = nil) -> Reply {
        DesignCore.value("tokens.chrome_scroller_track", Ask(track: self, position: position, knobStart: start, centeredAt: centeredAt),
                         else: Reply(travel: 0))
    }
}
