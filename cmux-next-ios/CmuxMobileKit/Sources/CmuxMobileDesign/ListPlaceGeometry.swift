#if os(iOS)
import CoreGraphics

/// Where a list that holds a window of its rows is among all of them: numbers only. The scroll
/// indicator over the whole list follows from it (`ListScrollKnob`): the Workspaces list's pages
/// (`WorkspacesListPages`), the agent chat's turns.
///
/// The place in the whole list comes from three counts the list has anyway (the rows before the
/// rows held, in them and after them) and one row's height for the rows that are not held: the
/// mean of the rows held, or the list's own measure (`rowMeasure`). No row is read or measured
/// for it.
public struct ListPlaceGeometry: Equatable, Sendable {
    public init() {}

    /// Rows before the pages held, in them, and after them.
    public var before = 0
    public var held = 0
    public var after = 0
    /// The length of the rows held (the list's content), of what shows of them between the bars,
    /// and of the stretch of the screen a scroll indicator moves in.
    public var content: CGFloat = 0
    public var visible: CGFloat = 0
    public var track: CGFloat = 0
    /// How far the list is scrolled into the rows held (0 at their top).
    public var scrolled: CGFloat = 0

    /// The system indicator's least length, and what it keeps clear at each end of its track,
    /// read off its frame (iOS 27).
    public static let shortest: CGFloat = 36
    public static let pad: CGFloat = 3
    /// Its least length while the list is pulled past an end.
    public static let squeezed: CGFloat = 8

    /// A row's height for the rows not held, when the list has its own measure of one (a chat's
    /// turns differ far more than a list's rows: `ChatListLength`). Nil: the mean of the rows held.
    public var rowMeasure: CGFloat?
    /// A row's mean height, headers and gaps shared out over the rows.
    public var row: CGFloat { rowMeasure ?? (held > 0 ? content / CGFloat(held) : 0) }
    /// The length of the whole list, and how far it scrolls.
    public var all: CGFloat { content + row * CGFloat(before + after) }
    public var range: CGFloat { all - visible }
    /// There is something to scroll, and room to show where.
    public var scrolls: Bool { visible > 0 && range > 0.5 && track > Self.shortest + Self.pad * 2 }

    /// The place in the whole list: 0 at its top, 1 at its end, past either while pulled past it.
    public var place: CGFloat { range > 0 ? (row * CGFloat(before) + scrolled) / range : 0 }

    /// An indicator over the whole list: its length at rest, and how far its top can travel.
    public var length: CGFloat { all > 0 ? max(Self.shortest, (track - Self.pad * 2) * visible / all) : Self.shortest }
    public var travel: CGFloat { max(0, track - Self.pad * 2 - length) }

    /// That indicator, from the track's start. Pulled past an end it shortens against that end,
    /// as the system's does.
    public var bar: (top: CGFloat, length: CGFloat) {
        let place = self.place
        let over = place < 0 ? -place * range : place > 1 ? (place - 1) * range : 0
        guard over > 0 else { return (Self.pad + place * travel, length) }
        let short = max(Self.squeezed, length - over)
        return (place < 0 ? Self.pad : track - Self.pad - short, short)
    }

    /// The place that puts that indicator's top at `top` (a finger holds it there).
    public func place(barTop top: CGFloat) -> CGFloat {
        travel > 0 ? min(max((top - Self.pad) / travel, 0), 1) : 0
    }

    /// At `place`: the row of the whole list at the top of the screen, and how far into the rows
    /// held the list is scrolled then (outside them: before 0, or past their end).
    public func rowAtTop(_ place: CGFloat) -> CGFloat { row > 0 ? place * range / row : 0 }
    public func scrolled(at place: CGFloat) -> CGFloat { place * range - row * CGFloat(before) }
}
#endif
