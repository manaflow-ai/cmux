/// Which slice of a long list stays in memory, around the row being read
/// (cmux-next-ios/docs/infinite-lists.md, rule 1).
///
/// A list keeps ``rows`` rows in memory and drops the rest. Indexes count rows of the window from its
/// newest end (index 0). The reader is kept in the middle half of the window: once the row being read
/// reaches the outer quarter on a side with more rows past it, the window moves so the reader is back
/// in the middle. Plain values, so the rules are tested without a list or a model.
public struct ListWindow: Sendable, Hashable {
    /// The fewest rows a bounded window keeps (``bounded(_:)``): two screens of the smallest rows.
    public static let minimumRows = 120

    /// Rows kept in memory.
    public let rows: Int

    /// A window of exactly `rows` rows (at least 1).
    public init(rows: Int) {
        self.rows = max(1, rows)
    }

    /// A window of about `rows` rows, never fewer than ``minimumRows``.
    public static func bounded(_ rows: Int) -> ListWindow {
        ListWindow(rows: max(minimumRows, rows))
    }

    /// Which way the window moves.
    public enum Toward: Sendable, Hashable {
        /// Toward the newest rows (index 0's side).
        case newer
        /// Toward the oldest rows.
        case older
    }

    /// Whether the window must move to hold the reader in its middle half: the reader is not in the
    /// window (`reader` nil), or it is in the outer quarter of a side that has more rows past it.
    /// `atNewest` and `atOldest` say the window's ends are the list's ends.
    public func needsRecenter(reader: Int?, atNewest: Bool, atOldest: Bool) -> Bool {
        guard let reader else { return true }
        return (reader < rows / 4 && !atNewest) || (reader > rows * 3 / 4 && !atOldest)
    }

    /// How many rows newer than the reader a recentered window starts: half a window, so the reader
    /// lands in its middle.
    public var recenterLead: Int { rows / 2 }

    /// Moving the window `toward` the rows past one of its ends, around the reader at index `reader`:
    /// how many rows newer than the reader the moved window starts. The reader ends a quarter window
    /// from the side the window leaves, so the window never passes the reader. Nil when the reader is
    /// already within that quarter (the window can't go further; asking again moves nothing).
    public func shift(_ toward: Toward, reader: Int) -> Int? {
        switch toward {
        case .older:
            guard reader > rows / 4 else { return nil }
            return rows / 4
        case .newer:
            guard reader < rows * 3 / 4 else { return nil }
            return rows * 3 / 4
        }
    }

    /// The rows a list shows of a window whose rows are partly still on their way from disk: the run
    /// of loaded rows around `center` (the reader's index), or the first loaded run when the reader's
    /// row is not loaded. A row still loading ends the run, and that side's edge shows a spinner.
    /// Nil when no row of the window is loaded.
    public static func shownRun(count: Int, center: Int, isLoaded: (Int) -> Bool) -> ClosedRange<Int>? {
        guard count > 0 else { return nil }
        var low = min(max(0, center), count - 1)
        if !isLoaded(low) {
            guard let first = (0..<count).first(where: isLoaded) else { return nil }
            low = first
        }
        var high = low
        while low > 0, isLoaded(low - 1) { low -= 1 }
        while high + 1 < count, isLoaded(high + 1) { high += 1 }
        return low...high
    }
}
