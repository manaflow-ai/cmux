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

    /// Creates a pane's text.
    /// - Parameter lines: History rows followed by screen rows, oldest first.
    /// - Parameter paneWidth: The pane's width in columns; values below 1 are stored as 1.
    /// - Parameter isTruncated: Whether the oldest history was left out.
    public init(lines: [String], paneWidth: Int, isTruncated: Bool) {
        self.lines = lines
        self.paneWidth = max(1, paneWidth)
        self.isTruncated = isTruncated
    }

    /// The most terminal rows `line` can take at ``paneWidth`` columns. Each Unicode
    /// scalar outside ASCII is counted as two columns, the most any character takes, so
    /// this never comes out under the rows tmux wrapped the line onto. Scalars skip the
    /// grapheme work of iterating characters, and count at least as many columns.
    /// - Parameter line: One of ``lines``.
    /// - Returns: The rows, at least 1.
    public func maximumRows(of line: String) -> Int {
        let columns = line.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
        return max(1, (columns + paneWidth - 1) / paneWidth)
    }
}
