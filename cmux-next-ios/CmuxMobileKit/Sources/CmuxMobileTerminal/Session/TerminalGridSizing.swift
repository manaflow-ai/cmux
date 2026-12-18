import CoreGraphics

/// The grid the phone claims, and how the page shows it while the soft
/// keyboard is up.
///
/// - A shell's rows are those of the keyboard-down layout, the toolbar's
///   bottom to the composer stack's resting top: the keyboard covers the
///   bottom of its document, which scrolls, and never resizes the PTY.
/// - A full-screen app (Claude Code, Codex, vim, htop) gets the rows above
///   the stack as it is now: with the soft keyboard up, the rows above the
///   keyboard. That is a real resize (Aziz, 2026-12-04, reversing the
///   2026-11-15 no-resize call: "never do anything artificial like this since
///   TUI programs constantly change"): the app redraws its own screen, its
///   header included, for the rows it has. Until that redraw arrives, the page
///   shows the grid it has, as it is: bottom-pinned to the composer stack (it
///   rides the keyboard's animation), its top clipped under the toolbar, and
///   `keyboardLift` moves it down only as far as the cursor's row needs. What
///   is on screen is always one contiguous slice of the real grid; nothing is
///   pinned, composed from other rows or predicted.
/// - `TerminalResizeSettle` debounces and deduplicates what reaches the Mac:
///   a keyboard shown and hidden inside the settle sends nothing.
public struct TerminalGridSizing: Equatable, Sendable {
    public var cellHeight: CGFloat

    public init(cellHeight: CGFloat) {
        self.cellHeight = cellHeight
    }

    /// The rows for the PTY: the content's top to `stackTop`, the composer
    /// stack's top (its resting top for a shell, its top now for a
    /// full-screen app).
    public func rows(stackTop: CGFloat, chromeTop: CGFloat) -> Int {
        max(1, Int(floor((stackTop - chromeTop) / max(1, cellHeight))))
    }

    /// How far a TUI's grid (bottom-pinned to the composer stack's top) moves
    /// down, in points, so the cursor's row stays visible while the keyboard
    /// covers the bottom of the page. 0 while the whole grid fits, or the
    /// cursor is already below the clipped top; never more than the clipped
    /// part. Whole rows, so no row is cut at the top edge by the lift itself.
    ///
    /// - Parameters:
    ///   - gridRows: rows of the grid (the claimed rows).
    ///   - visibleHeight: the TUI area's height now (toolbar to stack top).
    ///   - cursorRow: the cursor's row from the grid's top (nil: unknown).
    public func keyboardLift(gridRows: Int, visibleHeight: CGFloat, cursorRow: Int?) -> CGFloat {
        guard cellHeight > 0, gridRows > 0 else { return 0 }
        let clipped = CGFloat(gridRows) * cellHeight - max(0, visibleHeight)
        guard clipped > 0.5, let cursorRow, cursorRow >= 0 else { return 0 }
        let cursorTop = CGFloat(min(cursorRow, gridRows - 1)) * cellHeight
        guard cursorTop < clipped else { return 0 }
        let rows = ceil((clipped - cursorTop) / cellHeight - 0.001)
        return min(clipped, rows * cellHeight)
    }
}

/// When a new grid size reaches the Mac (user report 2026-10-14, "blinking
/// and oscillating"). Every resize makes the Mac reset the phone's mirror and
/// replay the whole history, and an inline TUI such as Codex redraw its whole
/// transcript. Layout passes measured the page mid-change (the toolbar or
/// keyboard insets in flux) and sent 53x39 then 53x42 40 ms apart: two resets
/// and two full redraws for nothing. A size goes to the Mac only once it has
/// held for `settle`; one that reverts before then is dropped. The first size
/// too: the page's session starts with it (`TerminalViewController`), and a
/// page is first laid out inside its chrome's first pass (a pushed workspace
/// measured 33 and 36 rows, the root tab bar still up and the top bar's inset
/// not yet the window's, before its 40, within 220 ms). Sent at once, that
/// size rode the attach and the settled one followed: the Mac's PTY resized
/// twice, an agent redrew twice, and the page's rows moved after they showed
/// (Aziz, 2026-12-15: "subtle layout shifts" in a terminal's first second).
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
        /// Wait `settle`, then ask `settled()`.
        case wait
        case nothing
    }

    /// The layout measured `size`.
    public mutating func measured(_ size: Size) -> Action {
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
