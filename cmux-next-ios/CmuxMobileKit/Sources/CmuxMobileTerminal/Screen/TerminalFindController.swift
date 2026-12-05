#if os(iOS)
import OSLog
import UIKit

private let findLog = Logger(subsystem: "dev.cmux.mobile", category: "terminal-find")

/// Find in the terminal (the Mac's Find…, Find Next, Find Previous and Hide Find Bar):
/// the system find bar (`UIFindInteraction`, Apple HIG "Searching") over the phone's
/// own copy of the terminal, its scrollback included. Every match is highlighted in
/// the rows; the selected one is brighter, and the page scrolls to it. The bar's
/// arrows and Return step through the matches, the count reads "2 of 5", and Done
/// (or Escape) ends the search and removes the highlights.
///
/// The screen supplies the rows and their geometry (as for ``TerminalSelectionController``):
/// the whole screen on the shell, the visible screen of a full-screen app.
@MainActor
final class TerminalFindController: NSObject, @MainActor UIFindInteractionDelegate {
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
    /// The bar closed: give the keyboard back to the terminal when it had it.
    var ended: (_ restoreFocus: Bool) -> Void = { _ in }

    private(set) var results = TerminalFindResults()
    private var interaction: UIFindInteraction?
    private let highlight = TerminalFindHighlightView()
    private var restoreFocus = false

    /// The find bar is up.
    var isActive: Bool { interaction?.isFindNavigatorVisible == true }

    func install(in view: UIView) {
        let interaction = UIFindInteraction(sessionDelegate: self)
        view.addInteraction(interaction)
        self.interaction = interaction
        highlight.isUserInteractionEnabled = false
        highlight.isHidden = true
    }

    /// Find… (the page menu, Cmd-F): shows the bar with the last query.
    func present(terminalHadFocus: Bool) {
        guard let interaction else { return }
        if !interaction.isFindNavigatorVisible {
            lowered = false
            restoreFocus = terminalHadFocus
            presentedAt = CACurrentMediaTime()
        }
        interaction.presentFindNavigator(showingReplace: false)
    }

    /// Find Next / Find Previous (Cmd-G, Shift-Cmd-G): opens the bar first when it is closed.
    func step(forward: Bool, terminalHadFocus: Bool) {
        guard let interaction else { return }
        guard interaction.isFindNavigatorVisible else { return present(terminalHadFocus: terminalHadFocus) }
        if forward { interaction.findNext() } else { interaction.findPrevious() }
    }

    /// Hide Find Bar (Escape in the bar does the same).
    func dismiss() {
        interaction?.dismissFindNavigator()
    }

    /// The soft keyboard stood under the bar since it opened.
    private var hadSoftKeyboard = false

    /// The keyboard moves to `visibleHeight` on screen. The bar is the keyboard's own accessory:
    /// with the soft keyboard lowered the system keeps the bar alone at the bottom of the screen,
    /// over the composer, and posts no hide (Aziz's phone, 2026-12-04: "it should just go away").
    /// A bar that never had a soft keyboard (a hardware keyboard) stays.
    func keyboardMoves(visibleHeight: CGFloat) {
        guard isActive else { return hadSoftKeyboard = false }
        if visibleHeight >= Self.softKeyboardAtLeast { return hadSoftKeyboard = true }
        // A keyboard that dips as the bar's field takes it from the terminal comes straight back.
        guard hadSoftKeyboard, CACurrentMediaTime() - presentedAt > Self.settles else { return }
        // A keyboard dragged down (the rows' interactive dismissal): no call of ours lowered it.
        lower()
    }

    /// The person lowers the keyboard while the bar is up (the key row's keyboard key, a drag):
    /// the bar is closed as its own Done closes it, which takes the bar and its keyboard down in
    /// the system's one animation, and the keyboard stays down after (`willLower`, `keyboardLowered`).
    /// Returns false when no bar is up.
    @discardableResult
    func lower() -> Bool {
        guard isActive, !lowered else { return lowered }
        hadSoftKeyboard = false
        restoreFocus = false
        lowered = true
        willLower()
        interaction?.dismissFindNavigator()
        return true
    }

    /// The bar is about to close with the keyboard: the system gives the keyboard back to the
    /// view that had it before the bar, which must refuse it.
    var willLower: () -> Void = {}

    /// When the bar was last asked for, and how long its keyboard takes to settle under it.
    private var presentedAt: CFTimeInterval = 0
    static let settles: CFTimeInterval = 0.6
    /// The bar is closing because the keyboard was lowered under it.
    private var lowered = false
    /// The bar closed with the lowered keyboard: the keyboard stays down.
    var keyboardLowered: () -> Void = {}

    /// A keyboard this tall on screen is the soft keyboard, not the bar alone (as the key row's
    /// `KeyBarClipping`).
    static let softKeyboardAtLeast: CGFloat = 100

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

    fileprivate func search(_ query: String, revealing: Bool = true, nearRow: Int? = nil) {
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
            interaction?.updateResultCount()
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
            self.interaction?.updateResultCount()
            self.redraw()
        }
    }

    fileprivate func highlightNext(forward: Bool) {
        results.step(forward: forward)
        if let match = results.selectedMatch { reveal(match) }
        interaction?.updateResultCount()
        redraw()
    }

    fileprivate func invalidate() {
        searchTask?.cancel()
        searchGeneration += 1
        results = TerminalFindResults()
        query = ""
        snapshot = nil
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
        interaction?.updateResultCount()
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

    // MARK: UIFindInteractionDelegate

    func findInteraction(_ interaction: UIFindInteraction, sessionFor view: UIView) -> UIFindSession? {
        TerminalFindSession(owner: self)
    }

    func findInteraction(_ interaction: UIFindInteraction, didEnd session: UIFindSession) {
        invalidate()
        hadSoftKeyboard = false
        let restore = restoreFocus
        restoreFocus = false
        ended(restore)
        if lowered {
            lowered = false
            keyboardLowered()
        }
    }
}

/// The find bar's session: the bar asks it to search and step, and reads its count.
@MainActor
private final class TerminalFindSession: UIFindSession {
    private weak var owner: TerminalFindController?

    init(owner: TerminalFindController) {
        self.owner = owner
        super.init()
    }

    override var resultCount: Int { owner?.results.matches.count ?? 0 }

    override var highlightedResultIndex: Int { owner?.results.selected ?? NSNotFound }

    override var supportsReplacement: Bool { false }

    override func performSearch(query: String, options: UITextSearchOptions?) {
        owner?.search(query)
    }

    override func highlightNextResult(in direction: UITextStorageDirection) {
        owner?.highlightNext(forward: direction == .forward)
    }

    override func invalidateFoundResults() {
        owner?.invalidate()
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
