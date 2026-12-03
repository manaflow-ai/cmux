import CmuxAgentQuestion
import CmuxMobileModel
import Foundation

/// A subagent's transcript in memory is a window over its newest items (gap 8, paging design §10,
/// L7): past ``limit`` items the oldest go to disk (`RowSpill`, for this run of the app), keeping
/// the newest ``keep``, and scrolling up brings them back a page at a time. Every item the phone
/// has came from the chat's own stream, so the window needs no read from the Mac: a page comes off
/// this phone's disk at once, offline too.
///
/// The spill holds whole rows: each entry is the items of one transcript row (a run of tool calls
/// is one row), so a page that comes back never splits a run and no row on screen changes its id.
enum SubagentWindow {
    /// The most items a subagent holds in memory while nobody reads its older rows.
    static let limit = 300
    /// The items a trim keeps (a trim only past ``limit``, so a streaming subagent does not spill
    /// one item per item).
    static let keep = 200
    /// Rows a page holds: one pop brings back this many rows.
    static let pageRows = 40

    /// The index before which `items` go to disk to keep about `keeping`: at a row's start (a run of
    /// calls stays whole), and never at or past a running call, an open ask, or an open question
    /// (their updates must find them). 0: nothing goes.
    static func cut(_ items: [TurnItem], keeping: Int) -> Int {
        let want = items.count - keeping
        guard want > 0 else { return 0 }
        var limit = want
        if let live = items.firstIndex(where: isLive) { limit = min(limit, live) }
        guard limit > 0 else { return 0 }
        let starts = TurnRowBuilder.rows(items, hidden: [], permissionTools: TurnRowBuilder.permissionTools(items)).starts
        // The last row that starts at or before the limit; a row that starts at 0 cuts nothing.
        return starts.last { $0 <= limit } ?? 0
    }

    /// `items[0..<cut]` as rows' items, oldest first (`cut` is a row start).
    static func rows(_ items: [TurnItem], cut: Int) -> [[TurnItem]] {
        guard cut > 0 else { return [] }
        let head = Array(items[0..<cut])
        let starts = TurnRowBuilder.rows(head, hidden: [], permissionTools: TurnRowBuilder.permissionTools(items)).starts
        // Each row runs to the next row's start: items no row draws (a hidden call) ride with the
        // row before them.
        var bounds = Array(starts.dropFirst())
        bounds.append(cut)
        var rows: [[TurnItem]] = []
        var from = 0
        for end in bounds where end > from {
            rows.append(Array(head[from..<end]))
            from = end
        }
        return rows
    }

    /// An item whose later updates must find it in memory.
    static func isLiveItem(_ item: TurnItem) -> Bool { isLive(item) }

    /// An item whose later updates must find it in memory.
    private static func isLive(_ item: TurnItem) -> Bool {
        switch item {
        case .tool(let call): call.isRunning
        case .permission(let record): record.resolution == nil
        case .question(let question): question.isPending
        default: false
        }
    }
}

/// One subagent's newer rows on disk while its reader is far above them, as segments in order:
/// the first holds the rows nearest the reader's window (its top the oldest of them), each later
/// one newer rows. Rows that land behind the window once its newest rows pass their keep start a
/// new segment at the end (`AgentChatStore.keepSubagentWindow`, `trimSubagentNewest`).
@MainActor
final class SubagentNewer {
    private(set) var spills: [RowSpill<[TurnItem]>] = []
    private let make: @MainActor (Int) -> RowSpill<[TurnItem]>
    private var made = 0
    /// Items on disk.
    var items = 0
    /// Their ids: a record that replays one is not added again at the end.
    var ids: Set<String> = []
    /// The last item shown; the items after it are the newest, held and not shown. Nil once a
    /// jump moved the window (its rows then move under the older spill).
    var gapAfter: String?
    /// A page is on its way back.
    var loading = false
    /// Jump to the end is moving these rows under the older spill.
    var draining = false
    var task: Task<Void, Never>?
    /// Items in memory past which the newest rows are measured again (`trimSubagentNewest`).
    var nextTrim = 0

    /// `make(n)` makes the `n`th segment's spill, each in its own folder.
    init(make: @escaping @MainActor (Int) -> RowSpill<[TurnItem]>) {
        self.make = make
    }

    private func segment() -> RowSpill<[TurnItem]> {
        made += 1
        return make(made)
    }

    /// Rows right below the window (oldest first), older than every row on disk.
    func pushNearest(_ rows: [[TurnItem]]) {
        if spills.isEmpty { spills = [segment()] }
        spills[0].push(rows)
    }

    /// Rows newer than every row on disk (oldest first).
    func pushNewest(_ rows: [[TurnItem]]) {
        let spill = segment()
        spill.push(rows)
        spills.append(spill)
    }

    /// The next page, oldest first; an emptied segment is dropped. Empty once the disk is.
    func pop() async -> [[TurnItem]] {
        while let first = spills.first {
            let page = await first.pop()
            if !page.isEmpty { return page }
            if spills.first?.directory == first.directory {
                first.discard()
                spills.removeFirst()
            }
        }
        return []
    }

    func discard() {
        for spill in spills { spill.discard() }
        spills = []
    }
}

/// One subagent's items on disk, newest page on top.
@MainActor
final class SubagentSpill {
    let rows: RowSpill<[TurnItem]>
    /// Items on disk.
    var items = 0
    /// Their ids: a record that replays one is not added again at the end.
    var ids: Set<String> = []
    /// A page is on its way back.
    var loading = false
    /// Its read (a jump waits for it).
    var task: Task<Void, Never>?

    init(rows: RowSpill<[TurnItem]>) {
        self.rows = rows
    }
}
