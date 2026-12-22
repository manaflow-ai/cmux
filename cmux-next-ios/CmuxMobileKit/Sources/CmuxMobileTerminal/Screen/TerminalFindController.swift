#if os(iOS)
import OSLog
import UIKit

private let findLog = Logger(subsystem: "dev.cmux.mobile", category: "terminal-find")

/// Find in the terminal (the Mac's Find…, Find Next, Find Previous and Hide Find Bar) over
/// the phone's own copy of the terminal, its scrollback included. Every match is highlighted
/// in the rows; the selected one is brighter, and the page scrolls to it.
///
/// The bar is the page's own (`TerminalFindRow`): it takes the composer's place in the dock
/// until Find ends, so it sits where the composer sits with the keyboard up or down. The
/// system's find bar (`UIFindInteraction`) is the keyboard's accessory: lowering the keyboard
/// left it alone at the bottom of the screen, over the composer (Aziz, 2026-12-04: "instead of
/// being under the composer bar, while find is on it replaces the composer bar until it's away").
///
/// The screen supplies the rows and their geometry (as for ``TerminalSelectionController``):
/// the whole screen on the shell, the visible screen of a full-screen app.
@MainActor
final class TerminalFindController {
    /// The rows to search: `rows[i]` is row `firstRow + i`, `wraps[i]` says it goes on
    /// (soft wrapped) on the next row. Nil when nothing can be read now.
    var readRows: () -> (rows: [String], wraps: [Bool], firstRow: Int, columns: Int)? = { nil }
    /// A cell's rect in the highlight host's coordinates.
    var rectFor: (TerminalCellPoint) -> CGRect = { _ in .zero }
    /// The rows the page draws now (only their matches are highlighted).
    var drawnRows: () -> Range<Int> = { 0..<0 }
    /// The view the highlights live in (the scroll view's content, or a full-screen app's host).
    var highlightHost: () -> UIView? = { nil }
    /// Brings `match` into view.
    var reveal: (TerminalFindResults.Match) -> Void = { _ in }
    /// The matches or the selected one changed: the bar's count follows.
    var changed: () -> Void = {}

    private(set) var results = TerminalFindResults()
    private let highlight = TerminalFindHighlightView()

    /// Find is on (its bar is in the composer's place).
    private(set) var isActive = false

    init() {
        highlight.isUserInteractionEnabled = false
        highlight.isHidden = true
    }

    func begin() {
        isActive = true
    }

    /// Find ends: the matches and their highlights go.
    func end() {
        guard isActive else { return }
        isActive = false
        invalidate()
    }

    /// Find Next / Find Previous (the bar's arrows, Return, Cmd-G, Shift-Cmd-G).
    func step(forward: Bool) {
        results.step(forward: forward)
        if let match = results.selectedMatch { reveal(match) }
        changed()
        redraw()
    }

    // MARK: Searching

    /// The rows as last read: one whole-screen read when the bar opens (and again after
    /// new output, the next time the query changes or the rows are replaced), never one
    /// per keystroke. Ghostty's reads take the terminal's lock.
    private var snapshot: TerminalFindRows?
    /// Output arrived since `snapshot` was read.
    private var snapshotStale = false
    /// The search running off the main thread, superseded by the next.
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    /// Rows Ghostty dropped (a running total, negative): a search that finishes after a drop
    /// moves its matches by the rows dropped while it ran.
    private var droppedRows = 0
    /// The query the bar asked for last (the results may still be for an older one).
    private var query = ""

    /// New output while the bar is up: the next search reads the rows again.
    func outputArrived() {
        if isActive { snapshotStale = true }
    }

    func search(_ query: String, revealing: Bool = true, nearRow: Int? = nil) {
        if snapshot == nil || snapshotStale, let source = readRows() {
            snapshot = TerminalFindRows(rows: source.rows, wraps: source.wraps, firstRow: source.firstRow, columns: source.columns)
            snapshotStale = false
        }
        self.query = query
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        let droppedAtStart = droppedRows
        guard let rows = snapshot, !query.isEmpty else {
            results = TerminalFindResults()
            changed()
            redraw()
            return
        }
        // The scan runs off the main thread on a copy of the rows; the newest search wins.
        searchTask = Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) {
                TerminalFindResults(rows: rows.rows, wraps: rows.wraps, firstRow: rows.firstRow, columns: rows.columns, query: query)
            }.value
            guard let self, !Task.isCancelled, generation == self.searchGeneration else { return }
            self.results = found
            // The snapshot's rows are numbered as before any drop that happened meanwhile.
            let moved = self.droppedRows - droppedAtStart
            if moved != 0 { self.results.shiftRows(by: moved) }
            if let nearRow { self.results.select(nearestRow: nearRow + moved) }
            findLog.notice("find: \(found.matches.count, privacy: .public) matches in \(rows.rows.count, privacy: .public) rows")
            if revealing, let match = self.results.selectedMatch { self.reveal(match) }
            self.changed()
            self.redraw()
        }
    }

    /// Waits for the newest search to end.
    func searched() async {
        while let search = searchTask {
            await search.value
            if search == searchTask { return }
        }
    }

    private func invalidate() {
        searchTask?.cancel()
        searchGeneration += 1
        results = TerminalFindResults()
        query = ""
        snapshot = nil
        changed()
        redraw()
    }

    /// The rows under the find changed wholesale (a full-screen app started or ended or
    /// was resized, the mirror was reset and replayed): search the new rows, near the same place.
    func rowsReplaced() {
        guard isActive, !query.isEmpty else { return }
        snapshot = nil
        search(query, revealing: false, nearRow: results.selectedMatch?.row)
    }

    /// Ghostty dropped its oldest rows: the matches keep their text.
    func shiftRows(by delta: Int) {
        droppedRows += delta
        guard !results.matches.isEmpty else { return }
        results.shiftRows(by: delta)
        changed()
        redraw()
    }

    /// Lays the highlights over the drawn rows again (the page moved, the document changed).
    func redraw() {
        guard !results.matches.isEmpty, let host = highlightHost() else {
            highlight.isHidden = true
            return
        }
        if highlight.superview !== host { host.addSubview(highlight) }
        let selected = results.selected
        var rects: [(CGRect, Bool)] = []
        for (index, match) in results.matches(in: drawnRows()) {
            for segment in match.segments {
                let first = rectFor(TerminalCellPoint(row: segment.row, column: segment.start))
                let last = rectFor(TerminalCellPoint(row: segment.row, column: segment.end))
                rects.append((first.union(last), index == selected))
            }
        }
        let bounds = rects.reduce(CGRect.null) { $0.union($1.0) }
        guard !bounds.isNull else {
            highlight.isHidden = true
            return
        }
        highlight.frame = bounds.insetBy(dx: -2, dy: -2)
        highlight.rects = rects.map { ($0.0.offsetBy(dx: -highlight.frame.minX, dy: -highlight.frame.minY), $0.1) }
        highlight.isHidden = false
        highlight.setNeedsDisplay()
        host.bringSubviewToFront(highlight)
    }
}

/// The rows a find searches, copied once from Ghostty.
struct TerminalFindRows: Sendable {
    var rows: [String]
    var wraps: [Bool]
    var firstRow: Int
    var columns: Int
}

/// Every match's cells tinted; the selected match brighter, with an outline.
private final class TerminalFindHighlightView: UIView {
    var rects: [(CGRect, Bool)] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) {
        for (cells, selected) in rects {
            let path = UIBezierPath(roundedRect: cells, cornerRadius: 2)
            (selected ? UIColor.systemYellow.withAlphaComponent(0.55) : UIColor.systemYellow.withAlphaComponent(0.25)).setFill()
            path.fill()
            if selected {
                UIColor.systemYellow.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
        }
    }
}
#endif
