/// The terminal a ``TerminalFindController`` drives.
///
/// The live conformer is the terminal session, which forwards to Ghostty's
/// search bindings on its current surface. Results come back through
/// ``TerminalFindController/receiveTotal(_:)`` and
/// ``TerminalFindController/receiveSelected(_:)``.
@MainActor
public protocol TerminalFindTarget: AnyObject {
    /// Searches for `needle` and highlights every match. An empty needle
    /// stops the search.
    func setSearchNeedle(_ needle: String)
    /// Selects the next or previous match; the terminal scrolls it into view.
    func navigateSearch(_ direction: TerminalFindDirection)
    /// Ends the search and removes every match highlight.
    func endSearch()
    /// Removes the terminal's text selection.
    func clearSelection()
    /// True while another mode owns the selection (copy mode's `v`), so
    /// closing find must leave it.
    var isSelectionPinned: Bool { get }
    /// Gives the keyboard back to the terminal.
    func focusTerminal()
    /// Shows the find bar now, in the event that opened it, building it on
    /// first use. The bar takes the keyboard before this returns when the
    /// controller asked for focus, so the key typed right after Cmd-F lands
    /// in the field and not in the terminal.
    func showFindBar()

    /// The daemon's whole-history search for this terminal, which serves a query with a case,
    /// whole-word or regex toggle on; nil where there is none (a terminal with no daemon): the bar
    /// then offers no toggles. A plain query is always Ghostty's search of the rows it holds.
    var historyFind: (any TerminalFindHistory)? { get }
    /// Scrolls `match` into view and selects it (the selection is the highlight, and stays on
    /// its text while the view scrolls). `columns` is the daemon terminal's width. False when the
    /// mirror does not hold that row or its text differs.
    func revealHistoryMatch(_ match: TerminalFindMatch, columns: Int) -> Bool
}

public extension TerminalFindTarget {
    var historyFind: (any TerminalFindHistory)? { nil }
    func revealHistoryMatch(_ match: TerminalFindMatch, columns: Int) -> Bool { false }
}
