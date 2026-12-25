import AppKit
import CmuxNextCompat
import CmuxNextCopyMode
import CmuxNextWakeups
import GhosttyNextKit

/// Cmd-hover and Cmd-click on links in one terminal, beyond what Ghostty and
/// ``TerminalPointerMods`` (the keys a pointer event carries) do on their own:
///
/// - Command pressed or released with the pointer still: Ghostty looks again
///   only when the pointer reaches another cell (or, without a program on the
///   mouse, on a key event, which a terminal without focus never gets). Each
///   modifier change, a link filter answer (``TerminalLinkFilter``) and a
///   Cmd-press send the pointer again after an off-grid position that clears
///   Ghostty's last cell, so the first cell the pointer reached shows and opens
///   its link. While the pointer is over this terminal, a modifier watcher
///   (``TerminalModifierMonitor``) reaches it focused or not.
/// - A link Ghostty found across rows the terminal wrapped: Ghostty underlines
///   only the pointer's row; this underlines the rest (the press stays Ghostty's).
/// - A URL or a path the program broke onto several rows, or a commit hash
///   (``TerminalWrappedLink``): every piece is underlined, the pointer is the hand
///   and either row opens the whole link; Ghostty never sees that press.

@MainActor final class TerminalLinkPointer {
    private weak var view: TerminalSurfaceView?
    /// A Cmd-press on a wrapped link: Ghostty never sees it, the release opens it.
    private var wrappedPress: TerminalWrappedLink?
    /// The view hid during such a press: its release, if it still comes, goes nowhere.
    private var swallowsRelease = false
    /// Lock-free gate telling off-main output/scroll paths whether a wrapped link is underlined
    /// and coalescing bursts to at most one in-flight `MainActor` wakeup.
    nonisolated final class ViewportMoveGate: Sendable {
        private let active = Atomic<Bool>(false)
        private let pending = Atomic<Bool>(false)
        private let dispatches = Atomic<Int>(0)

        nonisolated init() {}

        var isActive: Bool { active.load(ordering: .acquiring) }

        /// Total coalesced main-actor viewport-move wakeups claimed (diagnostics and benchmarks).
        var scheduledDispatches: Int { dispatches.load(ordering: .relaxed) }

        func setActive(_ isActive: Bool) {
            active.store(isActive, ordering: .releasing)
        }

        /// Returns true when a wrapped link is active and this caller won the single in-flight wakeup slot.
        func claimDispatch() -> Bool {
            guard active.load(ordering: .acquiring) else { return false }
            guard pending.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged else {
                return false
            }
            dispatches.add(1, ordering: .relaxed)
            return true
        }

        /// Releases the in-flight wakeup slot before `viewportMoved()` runs so concurrent output is never missed.
        func finishDispatch() {
            pending.store(false, ordering: .releasing)
        }

        /// Off-main output-lane callback that skips `MainActor` hops when idle and coalesces bursts.
        func makeOutputCallback(view: TerminalSurfaceView) -> @Sendable () -> Void {
            { [weak view, self] in
                guard claimDispatch() else { return }
                MainDelivery().later { [weak view] in
                    view?.linkPointer.handleCoalescedViewportMove()
                }
            }
        }
    }

    nonisolated let viewportMoveGate: ViewportMoveGate
    /// The wrapped link under the pointer, underlined.
    private(set) var wrapped: TerminalWrappedLink? {
        didSet { viewportMoveGate.setActive(wrapped != nil) }
    }
    private var wrappedCell: (column: Int, row: Int)?
    private var underlines: [NSView] = []
    private var cursorBeforeWrapped: NSCursor?
    /// The left button is down in this view (from its own press and release, not the
    /// hardware state, which reads up while the release is handled).
    private(set) var isPressing = false
    #if DEBUG
    /// Where a live check's synthetic pointer is, and the keys it holds; the real pointer and
    /// keyboard are elsewhere.
    var testPointer: NSPoint?
    var testFlags: NSEvent.ModifierFlags?
    #endif

    /// Installed while the pointer is over the view.
    private lazy var modifierMonitor = TerminalModifierMonitor { [weak self] flags in self?.modifiersChanged(flags) }

    init(view: TerminalSurfaceView, viewportMoveGate: ViewportMoveGate = ViewportMoveGate()) {
        self.view = view
        self.viewportMoveGate = viewportMoveGate
    }

    // MARK: Modifiers

    /// Command went down or up: look for a link under the still pointer again.
    func modifiersChanged(_ flags: NSEvent.ModifierFlags) {
        refresh(flags)
    }

    /// Sends the pointer's position again so Ghostty matches links at it now, even in
    /// the cell it last checked. Never while a button is down (Ghostty would report the
    /// off-grid move as a drag), except for the press Ghostty has not seen yet.
    func refresh(_ flags: NSEvent.ModifierFlags? = nil, at pressPoint: NSPoint? = nil) {
        let flags = flags ?? heldFlags
        guard pressPoint != nil || !buttonsDown, NSEvent.pressedMouseButtons & ~1 == 0 else { return }
        guard let view, view.isShown, let surface = view.surface, let point = pressPoint ?? pointerLocation,
              view.bounds.contains(point) else { return }
        let mods = GhosttyInput.mods(view.pointerFlags(flags))
        // Off the grid first: Ghostty forgets its last cell (no report: nothing is pressed).
        ghostty_surface_mouse_pos(surface, -1, -1, mods)
        ghostty_surface_mouse_pos(surface, point.x, view.bounds.height - point.y, mods)
        hoverWrapped(at: point, flags: flags, force: true)
    }

    // MARK: Pointer

    /// Whether any button is down: the left one as this view saw it, the others as the hardware says.
    var buttonsDown: Bool { isPressing || NSEvent.pressedMouseButtons & ~1 != 0 }

    /// Command, without Control (Control-click is the context menu).
    static func isLinkChord(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.contains(.command) && !flags.contains(.control)
    }

    /// The keys held now.
    private var heldFlags: NSEvent.ModifierFlags {
        #if DEBUG
        if let testFlags { return testFlags }
        #endif
        return NSEvent.modifierFlags
    }

    /// The pointer in view coordinates, where it is now.
    private var pointerLocation: NSPoint? {
        #if DEBUG
        if let testPointer { return testPointer }
        #endif
        guard let view else { return nil }
        return view.window.map { view.convert($0.mouseLocationOutsideOfEventStream, from: nil) }
    }

    /// After a move went to Ghostty.
    func moved(to point: NSPoint, flags: NSEvent.ModifierFlags) {
        modifierMonitor.install()
        guard !buttonsDown else { return }
        hoverWrapped(at: point, flags: flags, force: false)
    }

    /// A move event, which AppKit sends only with no button down: any press this view saw has
    /// ended, even one whose release went elsewhere.
    func movedWithoutButton() {
        isPressing = false
        swallowsRelease = false
    }

    func exited() {
        modifierMonitor.remove()
        isPressing = false
        if wrappedPress != nil { swallowsRelease = true }
        wrappedPress = nil
        clearWrapped()
        #if DEBUG
        testPointer = nil
        testFlags = nil
        #endif
    }

    /// A left press. True: this owns it and Ghostty must not see it.
    func mouseDown(_ event: NSEvent) -> Bool {
        wrappedPress = nil
        isPressing = true
        guard Self.isLinkChord(event.modifierFlags), let view else { return false }
        let point = view.convert(event.locationInWindow, from: nil)
        refresh(event.modifierFlags, at: point)
        let hovered = view.session?.model.hoveredLink
        // Ghostty opens a link it found whole itself; this owns only one it saw a piece of.
        // The hover's own hint, so the click opens what the underline shows.
        if let wrapped = wrappedLink(at: point, hint: hovered), wrapped.text != hovered, hovered.map({ wrapped.text.contains($0) }) ?? true {
            wrappedPress = wrapped
            return true
        }
        return false
    }

    /// A left release. True: this owned the press.
    func mouseUp(_ event: NSEvent) -> Bool {
        defer { isPressing = false }
        if swallowsRelease {
            swallowsRelease = false
            return true
        }
        guard let pressed = wrappedPress else { return false }
        wrappedPress = nil
        guard let view else { return true }
        let point = view.convert(event.locationInWindow, from: nil)
        // Released off the link: a cancelled click, as for any link.
        guard let cell = cell(at: point),
              pressed.segments.contains(where: { $0.row == cell.row && (($0.start)...($0.end)).contains(cell.column) }) else { return true }
        _ = view.session?.activateLink(pressed.text)
        return true
    }

    /// The shape Ghostty asked for while a link it found was under the pointer.
    private var heldCursor: NSCursor?

    /// Ghostty asked for `cursor` (its `mouse_shape`). True: a link is under the pointer with
    /// Command held (a wrapped one, or one Ghostty found), so the hand stays and `cursor` comes
    /// back when the link goes. A program that turns mouse tracking on or off, or sets its own
    /// pointer shape, otherwise replaces the hand over a link Ghostty underlines.
    func absorbsCursor(_ cursor: NSCursor) -> Bool {
        guard cursor != .pointingHand else { heldCursor = nil; return false }
        if wrapped != nil {
            cursorBeforeWrapped = cursor
            return true
        }
        guard let view, view.session?.model.hoveredLink != nil, view.cursor == .pointingHand,
              Self.isLinkChord(heldFlags) else { return false }
        heldCursor = cursor
        return true
    }

    /// Ghostty reports no link under the pointer now: a shape it asked for meanwhile applies.
    func linkLeft() {
        guard let cursor = heldCursor else { return }
        heldCursor = nil
        if wrapped == nil { view?.setCursor(cursor) }
    }

    // MARK: Wrapped links

    private func hoverWrapped(at point: NSPoint, flags: NSEvent.ModifierFlags, force: Bool) {
        guard Self.isLinkChord(flags), let cell = cell(at: point) else { return clearWrapped() }
        if !force, let last = wrappedCell, last == cell { return }
        wrappedCell = cell
        guard let link = wrappedLink(at: point, hint: view?.session?.model.hoveredLink) else { return clearWrapped(keepCell: true) }
        guard link != wrapped, let view else { return }
        wrapped = link
        showUnderlines(link)
        if cursorBeforeWrapped == nil { cursorBeforeWrapped = view.cursor }
        view.setCursor(.pointingHand)
    }

    /// The viewport moved (a scroll, output that scrolled it): the underlines sit on the rows
    /// the link had, over other text now. Look for the link under the pointer again (Leo,
    /// 2026-11-24: "sometimes the highlights in terminal just float and dont move when i scroll?").
    /// Coalesced entry point from the off-main output lane: clears the pending flag before
    /// reading the viewport so any output chunk arriving mid-refresh schedules a follow-up.
    func handleCoalescedViewportMove() {
        viewportMoveGate.finishDispatch()
        viewportMoved()
    }

    func viewportMoved() {
        guard wrapped != nil else { return }
        clearWrapped()
        guard !buttonsDown, let view, let point = pointerLocation, view.bounds.contains(point) else { return }
        hoverWrapped(at: point, flags: heldFlags, force: true)
    }

    #if DEBUG
    /// The viewport rows the underlines are drawn on.
    var underlinedRowsForTesting: [Int] {
        underlines.isEmpty ? [] : wrapped?.segments.map(\.row) ?? []
    }
    #endif

    private func clearWrapped(keepCell: Bool = false) {
        if !keepCell { wrappedCell = nil }
        guard wrapped != nil else { return }
        wrapped = nil
        for underline in underlines { underline.removeFromSuperview() }
        underlines.removeAll()
        if let view, let cursor = cursorBeforeWrapped, view.cursor == .pointingHand, view.session?.model.hoveredLink == nil {
            view.setCursor(cursor)
        }
        cursorBeforeWrapped = nil
    }

    private func showUnderlines(_ link: TerminalWrappedLink) {
        for underline in underlines { underline.removeFromSuperview() }
        underlines.removeAll()
        guard let view, let frame = cellFrame() else { return }
        let thickness = max(1, (frame.cellHeight / 16).rounded())
        let color = GhosttyRuntime.shared.copyCursorColor.cgColor
        for segment in link.segments {
            let cells = frame.rect(column: segment.start, row: segment.row, widthCells: segment.end - segment.start + 1)
            let line = NSView(frame: CGRect(x: cells.minX, y: cells.minY + thickness, width: cells.width, height: thickness))
            line.wantsLayer = true
            line.layer?.backgroundColor = color
            view.addSubview(line)
            underlines.append(line)
        }
    }

    /// The wrapped link at `point`, read from the viewport rows around it.
    func wrappedLink(at point: NSPoint, hint: String? = nil) -> TerminalWrappedLink? {
        guard let surface = view?.surface, let cell = cell(at: point) else { return nil }
        var metrics = ghostty_surface_grid_metrics_s()
        guard ghostty_surface_grid_metrics(surface, &metrics) else { return nil }
        let first = max(0, cell.row - TerminalWrappedLink.reach)
        let last = min(Int(metrics.rows) - 1, cell.row + TerminalWrappedLink.reach)
        guard first <= last else { return nil }
        let rows = (first...last).map { rowText(surface, row: $0, columns: Int(metrics.columns)) }
        guard let link = TerminalWrappedLink.find(rows: rows, firstRow: first, columns: Int(metrics.columns),
                                                  column: cell.column, row: cell.row, hint: hint) else { return nil }
        // A hash inside a link Ghostty found (an OSC 8 link's text) is that link's.
        if link.kind == .commit, hint != nil { return nil }
        // A path or a hash is a link when it names a file or a commit, as the click's own
        // resolver says. Not known yet: no link now; the answer sends the pointer again.
        // With no check (a host without a delegate) nothing says it does: no link.
        if link.kind != .web {
            guard let filter = view?.bridge.takeUnretainedValue().linkFilter, filter.hasCheck, filter.isLink(link.text) else { return nil }
        }
        return link
    }

    /// The viewport cell under `point` (view coordinates), or nil off the grid.
    func cell(at point: NSPoint) -> (column: Int, row: Int)? {
        guard let view, let surface = view.surface else { return nil }
        var metrics = ghostty_surface_grid_metrics_s()
        guard ghostty_surface_grid_metrics(surface, &metrics), metrics.cell_width > 0, metrics.cell_height > 0 else { return nil }
        let x = point.x - metrics.padding_left, y = view.bounds.height - point.y - metrics.padding_top
        guard x >= 0, y >= 0 else { return nil }
        let column = Int(x / metrics.cell_width), row = Int(y / metrics.cell_height)
        guard column < Int(metrics.columns), row < Int(metrics.rows) else { return nil }
        return (column, row)
    }

    private func cellFrame() -> CopyModeCursorFrame? {
        guard let view, let surface = view.surface else { return nil }
        var metrics = ghostty_surface_grid_metrics_s()
        guard ghostty_surface_grid_metrics(surface, &metrics) else { return nil }
        return CopyModeCursorFrame(cellWidth: metrics.cell_width, cellHeight: metrics.cell_height,
                                   paddingLeft: metrics.padding_left, paddingTop: metrics.padding_top,
                                   viewHeight: view.bounds.height)
    }

    private func rowText(_ surface: ghostty_surface_t, row: Int, columns: Int) -> String {
        guard let y = UInt32(exactly: row), let lastColumn = UInt32(exactly: max(columns - 1, 0)) else { return "" }
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: y),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: lastColumn, y: y),
            rectangle: false
        )
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else { return "" }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let pointer = text.text, text.text_len > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: pointer, count: Int(text.text_len)), as: UTF8.self)
    }
}
