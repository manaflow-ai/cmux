import Foundation

/// One pane's text as plain lines, oldest first: its tmux history, then its screen.
///
/// Read with `capture-pane -p -J`, so wrapped rows are joined into the line the
/// program printed and there are no escape sequences. A line that wrapped across
/// two capture chunks arrives as two lines.
///
/// ```swift
/// let text = RemoteTmuxPaneText(lines: ["$ make", "error: timeout"], paneWidth: 80, isTruncated: false)
/// let rows = text.maximumRows(of: text.lines[1])
/// ```
public struct RemoteTmuxPaneText: Equatable, Sendable {
    /// History rows followed by screen rows, oldest first.
    public let lines: [String]
    /// The pane's width in columns when it was read, for counting the rows a line wraps
    /// onto. At least 1.
    public let paneWidth: Int
    /// Whether history was left out: tmux held more rows than one read takes, or the
    /// oldest rows did not fit the find-window text budget.
    public let isTruncated: Bool
    /// How many of the last ``lines`` are the pane's screen rather than its history.
    public let screenLineCount: Int

    /// Creates a pane's text.
    /// - Parameter lines: History rows followed by screen rows, oldest first.
    /// - Parameter paneWidth: The pane's width in columns; values below 1 are stored as 1.
    /// - Parameter isTruncated: Whether the oldest history was left out.
    /// - Parameter screenLineCount: How many of the last `lines` are the screen; clamped to
    ///   `0...lines.count`. 0 treats every line as history.
    public init(lines: [String], paneWidth: Int, isTruncated: Bool, screenLineCount: Int = 0) {
        self.lines = lines
        self.paneWidth = max(1, paneWidth)
        self.isTruncated = isTruncated
        self.screenLineCount = min(max(0, screenLineCount), lines.count)
    }

    /// The most terminal rows `line` can take at ``paneWidth`` columns. Each Unicode
    /// scalar outside ASCII is counted as two columns, the most any character takes, and
    /// the line is wrapped the way a terminal wraps it: a character that doesn't fit in
    /// what is left of a row starts the next one. Wrapping wider characters never takes
    /// fewer rows, so this never comes out under the rows tmux wrapped the line onto.
    /// Scalars skip the grapheme work of iterating characters, and count at least as many
    /// columns.
    /// - Parameter line: One of ``lines``.
    /// - Returns: The rows, at least 1.
    public func maximumRows(of line: String) -> Int {
        var rows = 1
        var column = 0
        for scalar in line.unicodeScalars {
            let width = scalar.isASCII ? 1 : 2
            if column > 0, column + width > paneWidth {
                rows += 1
                column = 0
            }
            column += width
        }
        return rows
    }
}
