import CoreGraphics
#if os(iOS)
import CmuxMobileLinkFFI

/// The grid the phone claims, and how the page shows it while the soft
/// keyboard is up (Leo, 2026-11-12: "the resizing is so wack when j tap the
/// thijg"; 2026-11-15: "i meant previously there was the thing that stopped
/// the resizing when you closed the ios built in keyboard").
///
/// The rules are Rust's (`cmux_terminal_projection::keyboard`, through
/// cmux-mobile-link-ffi `terminal_grid_sizing`), shared with Android: the
/// keyboard-down rows (the soft keyboard never resizes the Mac's PTY), the
/// whole-row `keyboardLift` that keeps the cursor's row on screen, and the
/// top exception (Leo, 2026-11-15: "add the top exception? why roll the
/// whole thing back") that pins the app's first `headerRows` rows over a body
/// that keeps the cursor in view. UIKit measures and moves the views; only
/// the page's own size, its chrome and the font change the rows, and
/// `TerminalResizeSettle` debounces what reaches the Mac.
public struct TerminalGridSizing: Equatable, Sendable {
    public var cellHeight: CGFloat
    /// The app's rows pinned above the body while the keyboard clips its top
    /// (capped at a third of the visible rows).
    public var headerRows: Int

    public static let defaultHeaderRows = Int(terminalDefaultHeaderRows())

    public init(cellHeight: CGFloat, headerRows: Int = TerminalGridSizing.defaultHeaderRows) {
        self.cellHeight = cellHeight
        self.headerRows = headerRows
    }

    /// Where a full-screen app's grid sits while the keyboard clips it.
    public struct KeyboardPlacement: Equatable, Sendable {
        /// How far the grid moves down (points).
        public var lift: CGFloat
        /// The grid's first rows pinned at the top of the area (0: none).
        public var headerRows: Int
        /// Points under the header rows that the header also covers (Leo,
        /// 2026-11-29: "the thing clashes"). 0: none.
        public var headerCover: CGFloat

        public init(lift: CGFloat, headerRows: Int, headerCover: CGFloat = 0) {
            self.lift = lift
            self.headerRows = headerRows
            self.headerCover = headerCover
        }
    }

    /// The top exception's placement. `areaRows`: the area's rows when the
    /// host grid is shorter and sits at its top.
    public func keyboardPlacement(gridRows: Int, visibleHeight: CGFloat, cursorRow: Int?,
                                  areaRows: Int? = nil) -> KeyboardPlacement {
        let placement = terminalKeyboardPlacement(
            cellHeight: Double(cellHeight), headerRows: Int64(headerRows), gridRows: Int64(gridRows),
            visibleHeight: Double(visibleHeight), cursorRow: cursorRow.map(Int64.init), areaRows: areaRows.map(Int64.init))
        return KeyboardPlacement(lift: CGFloat(placement.lift), headerRows: Int(placement.headerRows),
                                 headerCover: CGFloat(placement.headerCover))
    }

    /// The rows for the PTY: keyboard-down geometry only.
    public func rows(restingStackTop: CGFloat, chromeTop: CGFloat) -> Int {
        Int(terminalPtyRows(cellHeight: Double(cellHeight), restingStackTop: Double(restingStackTop),
                            chromeTop: Double(chromeTop)))
    }

    /// How far a TUI's grid moves down, in whole rows, so the cursor's row
    /// stays visible above the keyboard (nil cursor: unknown, no lift).
    public func keyboardLift(gridRows: Int, visibleHeight: CGFloat, cursorRow: Int?) -> CGFloat {
        CGFloat(terminalKeyboardLift(cellHeight: Double(cellHeight), gridRows: Int64(gridRows),
                                     visibleHeight: Double(visibleHeight), cursorRow: cursorRow.map(Int64.init)))
    }
}
#endif

/// When a new grid size reaches the Mac (user report 2026-10-14, "blinking
/// and oscillating"). Every resize makes the Mac reset the phone's mirror and
/// replay the whole history, and an inline TUI such as Codex redraw its whole
/// transcript. Layout passes measured the page mid-change (the toolbar or
/// keyboard insets in flux) and sent 53x39 then 53x42 40 ms apart: two resets
/// and two full redraws for nothing. A size goes to the Mac only once it has
/// held for `settle`; one that reverts before then is dropped. The first size
/// goes at once (the attach needs it).
public struct TerminalResizeSettle: Equatable, Sendable {
    public struct Size: Equatable, Sendable {
        public var columns: Int
        public var rows: Int
        public init(columns: Int, rows: Int) { self.columns = columns; self.rows = rows }
    }

    public static let settle: Duration = .milliseconds(250)

    /// The size the Mac was last given.
    public private(set) var applied: Size?
    /// A size measured but not yet sent.
    public private(set) var pending: Size?

    public init() {}

    public enum Action: Equatable, Sendable {
        /// Send now (the first size).
        case sendNow(Size)
        /// Wait `settle`, then ask `settled()`.
        case wait
        case nothing
    }

    /// The layout measured `size`.
    public mutating func measured(_ size: Size) -> Action {
        guard let applied else {
            self.applied = size
            pending = nil
            return .sendNow(size)
        }
        if size == applied {
            pending = nil
            return .nothing
        }
        if pending == size { return .nothing }
        pending = size
        return .wait
    }

    /// `settle` passed since the last change: the size to send, if any.
    public mutating func settled() -> Size? {
        guard let size = pending else { return nil }
        pending = nil
        applied = size
        return size
    }
}
