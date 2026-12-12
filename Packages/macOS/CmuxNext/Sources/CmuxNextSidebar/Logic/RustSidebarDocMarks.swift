import Foundation

/// The `marks` op's answers (`RustSidebarDocListing.MarksRequest`), kept with the document's mirror while the
/// document's archived items and in-group pins stay the same (`SidebarMirror.marks`).
///
/// The op answers each row from the row alone (its item, whether it is a group's member) and the two sets, so an
/// answer stands for that row until a set changes. An arrange asked about every listed row on every set; this asks
/// about the rows it holds no answer for (one added workspace: one row), in one call, and makes no call when it holds
/// them all. The rule stays the op's: nothing here decides a mark.
@MainActor final class RustSidebarDocMarks {
    typealias Row = RustSidebarDocListing.MarksRequest.Row
    typealias Mark = RustSidebarDocListing.MarksReply.Mark

    /// Off (`CMUX_NEXT_SIDEBAR_MARKS_MEMO=0`), an arrange asks about every row and writes every row, as before.
    nonisolated static let isOn = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_MARKS_MEMO"] != "0"

    /// The sets the answers were given under, their sorted forms for the request, and the answers.
    private var archived: Set<String> = []
    private var pinned: Set<String> = []
    private var sorted: (archived: [String], pinned: [String]) = ([], [])
    private var known: [Row: Mark] = [:]

    nonisolated init() {}

    /// Each row's marks, in `rows`' order. A row the op gives no answer for draws neither archived nor pinned.
    /// `kept`: the answers the document's mirror holds; with none (a list no document store arranges) every row is asked about.
    static func marks(of rows: [Row], archived: Set<String>, pinned: Set<String>, kept: RustSidebarDocMarks?) -> [Mark] {
        if isOn, let kept { return kept.marks(of: rows, archived: archived, pinned: pinned) }
        return ask(rows, archived.sorted(), pinned.sorted()) ?? Array(repeating: Mark(archived: false, pinned_in_group: false), count: rows.count)
    }

    private func marks(of rows: [Row], archived: Set<String>, pinned: Set<String>) -> [Mark] {
        // The same sets (one storage compare when the document did not change), and answers for rows long gone
        // dropped once they outnumber the list several times.
        let stands = archived == self.archived && pinned == self.pinned && known.count <= 4 * rows.count + 1024
        (self.archived, self.pinned) = (archived, pinned)
        if !stands {
            sorted = (archived.sorted(), pinned.sorted())
            known.removeAll(keepingCapacity: true)
        }
        let none = Mark(archived: false, pinned_in_group: false)
        var marks: [Mark] = []
        marks.reserveCapacity(rows.count)
        var unknown: [Int] = []
        for (index, row) in rows.enumerated() {
            if let mark = known[row] {
                marks.append(mark)
            } else {
                marks.append(none)
                unknown.append(index)
            }
        }
        guard !unknown.isEmpty, let reply = Self.ask(unknown.map { rows[$0] }, sorted.archived, sorted.pinned) else { return marks }
        for (index, mark) in zip(unknown, reply) {
            marks[index] = mark
            known[rows[index]] = mark
        }
        return marks
    }

    /// One `marks` call for `rows`; nil when the op does not answer for each of them.
    private static func ask(_ rows: [Row], _ archived: [String], _ pinned: [String]) -> [Mark]? {
        SidebarPerfCounters.add(.docMarkRows, rows.count)
        let request = RustSidebarDocListing.MarksRequest(rows: rows, archived: archived, pinned: pinned)
        let reply = RustSidebarClient.call(RustSidebarDocListing.op, request, as: RustSidebarDocListing.MarksReply.self)?.marks
        return reply?.count == rows.count ? reply : nil
    }
}
