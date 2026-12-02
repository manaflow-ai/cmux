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
/// When a new grid size reaches the Mac (user report 2026-10-14, "blinking
/// and oscillating"): a size goes to the Mac only once it has held for
/// `settle`, one that reverts before then is dropped, and the first goes at
/// once (the attach needs it). The rules are Rust's
/// (`cmux_terminal_projection::resize`, through cmux-mobile-link-ffi
/// `terminal_resize`); this value type keeps the state and the page sleeps.
public struct TerminalResizeSettle: Equatable, Sendable {
    public struct Size: Equatable, Sendable {
        public var columns: Int
        public var rows: Int
        public init(columns: Int, rows: Int) { self.columns = columns; self.rows = rows }

        init(_ size: TerminalGridSize) { self.init(columns: Int(size.columns), rows: Int(size.rows)) }
        var ffi: TerminalGridSize { TerminalGridSize(columns: Int64(columns), rows: Int64(rows)) }
    }

    public static let settle: Duration = .milliseconds(Int64(terminalResizeSettleMs()))

    private var state = TerminalResizeSettleState(applied: nil, pending: nil)

    /// The size the Mac was last given.
    public var applied: Size? { state.applied.map(Size.init) }
    /// A size measured but not yet sent.
    public var pending: Size? { state.pending.map(Size.init) }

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
        let measured = terminalResizeSettleMeasured(state: state, size: size.ffi)
        state = measured.state
        switch measured.action {
        case .sendNow(let size): return .sendNow(Size(size))
        case .wait: return .wait
        case .nothing: return .nothing
        }
    }

    /// `settle` passed since the last change: the size to send, if any.
    public mutating func settled() -> Size? {
        let settled = terminalResizeSettleSettled(state: state)
        state = settled.state
        return settled.size.map(Size.init)
    }
}
#endif
