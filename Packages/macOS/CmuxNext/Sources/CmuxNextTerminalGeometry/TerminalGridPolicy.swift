/// A fit and the backing pixel dimensions of its cells from the same surface measurement.
/// Padding is outside the terminal's coordinate space.
public nonisolated struct TerminalGridReport: Hashable, Sendable {
    public let grid: TerminalGridSize
    public let cellWidth: Int
    public let cellHeight: Int

    public init(grid: TerminalGridSize, cellWidth: Int, cellHeight: Int) {
        self.grid = grid
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
    }
}

/// Which grid one terminal surface renders and which grid it reports.
///
/// Two grids meet here: the grid the view's pixel size fits (`desired`) and
/// the grid the PTY owner announced (`announced`, a `.resize` event in
/// stream order). A mirror must render the PTY's grid at every point in the
/// byte stream, or output lands in the wrong cells, and a shell that pads
/// to `$COLUMNS` (zsh's PROMPT_SP `%` mark after Ctrl-C) wraps visibly.
///
/// One owner decides PTY geometry: whoever announces grids (the cmux-tui
/// daemon). Once a grid was announced the surface renders only announced
/// grids. The view's own grid is a request: an owner reports it once per
/// change, and the surface resizes when the announcement that applies it
/// arrives. A request the daemon does not apply (another client holds
/// geometry, a report coalesced away, a release) therefore never shows as a
/// grid the PTY does not have. A terminal whose IO never announces (a bare
/// local PTY, resized synchronously by the report) renders the view grid.
public nonisolated struct TerminalGridPolicy: Sendable {
    /// Whether this view's size is reported to the PTY owner.
    public var ownsGeometry: Bool
    /// Latest grid the PTY owner announced.
    public private(set) var announced: TerminalGridSize?
    /// Latest grid the view's pixel size fits.
    public var desired: TerminalGridSize? { desiredReport?.grid }
    public private(set) var desiredReport: TerminalGridReport?
    /// Last grid reported to the PTY owner.
    public var reported: TerminalGridSize? { reportedReport?.grid }
    private var reportedReport: TerminalGridReport?

    public init(ownsGeometry: Bool) {
        self.ownsGeometry = ownsGeometry
    }

    /// The grid the surface renders: the announced grid once there is one,
    /// the view's fit before that.
    public var rendered: TerminalGridSize? { announced ?? desired }

    /// The grid to impose on the surface, or nil to size it to the view
    /// (nothing announced yet).
    public var gridToRender: TerminalGridSize? { announced }

    /// The view now fits `grid`. Returns the grid to report, if any: each
    /// distinct grid or cell size once, or again when `force` is set (a new owner).
    ///
    /// `holding`: the view is on a layout spring (a Cmd-Shift-Enter zoom, a split, a close), so
    /// its size changes on every display frame. The grid is not reported then: each report is a
    /// PTY resize, a shell redraw and a reflow at the owner, and announcements arriving frames
    /// behind the view made the zoom stutter and its text jump. ``releaseHeld()`` reports the
    /// last held grid once, when the spring lands.
    public mutating func viewSized(_ grid: TerminalGridSize, force: Bool = false, holding: Bool = false) -> TerminalGridSize? {
        viewSized(TerminalGridReport(grid: grid, cellWidth: 0, cellHeight: 0), force: force, holding: holding)?.grid
    }

    public mutating func viewSized(_ report: TerminalGridReport, force: Bool = false, holding: Bool = false) -> TerminalGridReport? {
        desiredReport = report
        guard ownsGeometry, force || heldForce || report != reportedReport else {
            held = false
            return nil
        }
        guard !holding else {
            held = true
            heldForce = heldForce || force
            return nil
        }
        (held, heldForce) = (false, false)
        reportedReport = report
        return report
    }

    /// The next report goes even at the grid the owner has (a new owner: `TerminalSession.init`), whichever
    /// path makes it: a view shown while it joins a pane on a spring reports through ``finalSized(_:)``.
    public mutating func forceNextReport() { heldForce = true }

    /// Whether a grid waits for ``releaseHeld()``.
    public private(set) var held = false
    private var heldForce = false

    /// The grid the view's layout spring will land at, reported at its start (``finalSized(_:)``);
    /// nil at rest.
    public private(set) var final: TerminalGridSize?

    /// The view's layout spring (a split, a close) will land at a size that fits `grid`. Returns the
    /// grid to report now, at the start (nil when the owner already has it): the program in the
    /// terminal redraws at its final size while the pane moves (Lawrence 2026-10-23), and the
    /// landing at that grid reports nothing more (``releaseHeld()``).
    public mutating func finalSized(_ grid: TerminalGridSize) -> TerminalGridSize? {
        finalSized(TerminalGridReport(grid: grid, cellWidth: 0, cellHeight: 0))?.grid
    }

    public mutating func finalSized(_ report: TerminalGridReport) -> TerminalGridReport? {
        guard ownsGeometry else { return nil }
        final = report.grid
        guard heldForce || report != reportedReport else { return nil }
        heldForce = false
        reportedReport = report
        return report
    }

    /// Whether the surface may draw its reflow preview (the view's grid, before the owner announces
    /// it).
    ///
    /// `followingPane`: the view takes its pane's size in every frame of the spring (a key resize, cmux-ad
    /// m14 and m18). The preview then stays on: each frame draws
    /// the grid its size fits, with the cursor row in view, whatever grid the owner has.
    ///
    /// Otherwise not while a final grid was reported that the view does not fit yet (a size the view
    /// only passes through): the surface then draws the owner's grid, cropped or padded.
    public func previewsViewGrid(followingPane: Bool) -> Bool {
        guard let final, !followingPane else { return true }
        return final == desired
    }

    /// The view's layout spring landed (or stopped): its final grid no longer stands in for the view's.
    public mutating func motionLanded() {
        final = nil
    }

    /// The layout spring landed: the grid held while it moved, to report once (nil when none
    /// waits or the view is back at the reported grid, the final grid sent at the start).
    public mutating func releaseHeld() -> TerminalGridSize? {
        final = nil
        guard held, let desiredReport else { return nil }
        return viewSized(desiredReport)?.grid
    }

    /// The PTY owner announced `grid` at this point in the stream.
    public mutating func announce(_ grid: TerminalGridSize) {
        announced = grid
    }
}
