/// One section of the structural pass as the row feed keeps it from one pass to the next
/// (``SidebarRowFeed/keep(_:asked:owners:)``, ``SidebarRowFeed/kept(_:)``).
///
/// The pass named every listed workspace on every run: one call, one mapping closure and one look-up a row, whatever
/// changed, so a change to one group cost the whole session's rows again. A section whose members are the ones of the
/// last pass, in the same order, has nothing to name: its rows are the ones the feed holds. The feed writes each row
/// it maps again into the section that holds it, so the rows here are current when the next pass asks for them, and
/// a pass that keeps every section walks no row in the feed.
///
/// Only the pass after the one that named or kept a section may keep it: a section a pass did not ask for (another
/// space's, a machine that left) may have lost rows to the feed's parking, and is named again.
@MainActor
public final class SidebarKeptRows {
    /// The section's rows in order, each as the feed mapped it last.
    public internal(set) var rows: [SidebarWorkspace]
    /// Every workspace the pass asked a listing of for the section: its rows, and the members that do not list.
    let asked: [WorkspaceID]
    /// The feed's generation when the section was named (`SidebarKeptPass.generation`).
    let generation: UInt64
    /// The pass that named the section or kept it last.
    var pass: UInt64
    /// False once another section took one of its rows: the feed writes that row there from then on.
    var valid = true

    init(rows: [SidebarWorkspace], asked: [WorkspaceID], generation: UInt64, pass: UInt64) {
        self.rows = rows
        self.asked = asked
        self.generation = generation
        self.pass = pass
    }
}

/// What the current pass kept, as the feed counts it: with every row either named or kept, its fill parks nothing and
/// walks nothing.
struct SidebarKeptPass {
    /// Moves when no kept section may stand again: the pass's inputs changed (every row maps again), a listing
    /// flipped (a section's members list differently), or the feed was reset.
    var generation: UInt64 = 0
    /// The sections the current pass kept.
    var used: [SidebarKeptRows] = []
    /// Their rows, and the workspaces they asked a listing of (a standing row's listing counts here too).
    var rows = 0
    var asked = 0
    /// The rows the current pass took one by one in sections whose members changed (``SidebarRowFeed/standing(_:)``).
    var stood = 0
    /// The listings the current pass asked itself (``SidebarRowFeed/lists(_:rule:)``).
    var listed = 0
    /// A fill ran since the last pass began. A pass with no fill after it named rows that nothing mapped: the next
    /// pass keeps none of its sections.
    var filled = true
    /// The current pass named a row or asked a listing twice, or named a row of a section it kept (a workspace that
    /// two sections list): its counts prove nothing, and its fill walks every row and listing as before.
    var twice = false

    /// A new pass: nothing kept yet.
    mutating func begin() {
        if !filled { generation &+= 1 }
        used.removeAll(keepingCapacity: true)
        (rows, asked, stood, listed, filled, twice) = (0, 0, 0, 0, false, false)
    }
}
