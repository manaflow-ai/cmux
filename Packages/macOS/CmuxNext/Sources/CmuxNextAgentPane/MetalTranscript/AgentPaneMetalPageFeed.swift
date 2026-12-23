import CmuxMetalTranscriptCore
import CmuxNextCompat
import Foundation
import os
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript

/// Reads the rows the agent page posts (``AgentPaneMetalPageBatch``) off the main thread, in order, and hands the view's
/// changes to the main actor. The page waits for each post's answer before its next, so a slow app gets fewer, larger
/// posts and never a queue of them.
actor AgentPaneMetalPageFeed {
    /// A change to draw, and the list it belongs to.
    struct Update: Sendable {
        var session: String
        /// The page's number for the list; 0 for rows kept from the chat's last opening.
        var number: Int
        /// nil: nothing is kept for the chat (``AgentPaneMetalPageFeed/open(_:kept:)``), so the records path draws it.
        var change: AgentPaneMetalFeed.Change?
        /// The rows that wait for the reader to be near (``AgentPaneMetalPageRow/asks``).
        var asks: Set<String> = []
        /// What each of its rows stands for in the page's transcript.
        var rows: [String: AgentPaneMetalPlace.Row] = [:]
        /// The row what came since the reader looked begins at (``AgentPaneMetalPageRow/since``), when there is any.
        var since: String?
        /// The reader sent a prompt (``AgentPaneMetalPageBatch/sent``).
        var sent = false
        /// Whether the chat goes on after the list's last row (``AgentPaneMetalPageBatch/goesOn``).
        var goesOn = false
        /// The page's Find, with a change of it and with every whole list.
        var find: AgentPaneMetalPageBatch.Find?
        /// The page's theme, when it told of another, and the one of the chat's last opening with its kept rows.
        var colors: [MacPageColors] = []
        /// The page's look, told as its colours are.
        var look: MacPageLook?
        /// The colours of the rows the page laid out itself, all of them, when there are more or others; with every whole list.
        var paints: [RGBA]?
        /// The comments on replies' words, told as Find is.
        var notes: AgentPaneMetalPageBatch.Notes?
        /// What the page brings into view, by the rows of this change.
        var go: AgentPaneMetalPageBatch.Go?
        /// The equations typeset since the last change; with a whole list, all there are.
        var equations: [Equation: EquationLayout] = [:]
        /// When it was made, off the main thread.
        var made = Date()
    }

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "metal-transcript")
    private let snapshots: AgentPaneMetalRowSnapshots
    private let apply: @Sendable (Update) -> Void
    private let pictures: @Sendable ([AgentPaneMetalPageBatch.Picture]) -> Void
    private var list: AgentPaneMetalPageList
    /// Whether the view was given the whole of ``list``: only then do its later changes mean anything there.
    private var given = false
    /// The row the reader is on in what the view draws, which the page's list does not have yet (``hold(_:list:)``).
    private var wanted: AgentPaneScrollAnchor?
    /// The reader sent a prompt that the view was not told of yet.
    private var sent = false
    /// Whether the chat goes on after ``list``, and what the view was told of it.
    private var goesOn = false, toldGoesOn = false
    /// The page's Find in ``list``, and whether the view was not told of it yet.
    private var find = AgentPaneMetalPageBatch.Find.closed, finds = false
    /// The page's colours the view was not told of yet.
    private var colors: [MacPageColors] = []
    /// Its look, when the view was not told of it yet.
    private var look: MacPageLook?
    /// The colours of the faces in ``list``, by the page's numbers for them, and whether the view was not told of them yet.
    private var paints: [RGBA] = [], repaints = false
    /// The comments in ``list``, and whether the view was not told of them yet.
    private var notes = AgentPaneMetalPageBatch.Notes.none, comments = false
    /// What the page brings into view, when the view was not told of it yet.
    private var go: AgentPaneMetalPageBatch.Go?
    /// The equations it was not given yet.
    private var equations: [Equation: EquationLayout] = [:]

    /// `pictures`: takes the ones the page was asked for, whatever list the view draws.
    init(snapshots: AgentPaneMetalRowSnapshots, apply: @escaping @Sendable (Update) -> Void,
         pictures: @escaping @Sendable ([AgentPaneMetalPageBatch.Picture]) -> Void = { _ in }) {
        self.snapshots = snapshots
        self.pictures = pictures
        self.apply = apply
        list = AgentPaneMetalPageList(inks: snapshots.inks)
    }

    /// Takes one post. True when it does not follow the last one or does not read, and the page should send its whole list again:
    /// it stops after a second list the app took nothing of (metalRows, `gaveUp`).
    /// `keeps`: the chat's rows may be kept for its next opening (never an incognito chat's).
    func take(_ post: String, keeps: Bool) -> Bool {
        guard let batch = try? JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(post.utf8)) else {
            Self.logger.error("a post of the page's rows does not read (\(post.utf8.count, privacy: .public) bytes)")
            return true
        }
        if let sent = batch.pics, !sent.isEmpty { pictures(sent) }
        if batch.g != list.number || batch.s != list.session { (given, find, notes, go, goesOn) = (false, .closed, .none, nil, false) }
        if let new = batch.goesOn { goesOn = new }
        if let new = batch.find { (find, finds) = (new, true) }
        if let new = batch.notes { (notes, comments) = (new, true) }
        if let new = batch.paints { (paints, repaints) = (Array(paints.prefix(max(0, new.from))) + new.list.map { RGBA(page: $0) }, true) }
        if let new = batch.go { go = new }
        if let new = batch.colors { colors.append(new); snapshots.wear(new) }
        if let new = batch.look { look = new; snapshots.wear(new) }
        if batch.math != nil || batch.fonts != nil { equations.merge(snapshots.equations.take(batch.math ?? [], fonts: batch.fonts ?? [])) { $1 } }
        if batch.s != list.session { wanted = nil; sent = false }
        if batch.sent == true { sent = true; wanted = nil }
        switch list.take(batch) {
        case .lost: return true
        case .waits: return false
        case .ops(let ops, let rows):
            if given {
                if !ops.isEmpty || sent || goesOn != toldGoesOn || finds || comments || repaints || go != nil || !colors.isEmpty || look != nil || !equations.isEmpty { send(.ops(ops), rows: rows) }
            } else if list.draws, reaches {
                // A page that just loaded has no rows yet: what the view shows of the chat stays until it has.
                giveWhole()
            }
            // Nor are the first rows of a chat still loading kept over the whole of it.
            if keeps, given, list.draws { snapshots.keep(list.rows, for: list.session, paints: paints, streaming: ops.allSatisfy(\.isText)) }
            return false
        }
    }

    /// Chat `session` opened in the pane: the page's list when it is already of that chat, else the rows kept from its last
    /// opening (`kept`, else in memory or on disk), else a change of nil.
    func open(_ session: String) async {
        if list.draws, AgentPaneMetalPageBatch.shows(list.session, session: session) { return giveWhole() }
        let kept = await snapshots.rows(for: session)
        guard !Task.isCancelled else { return }
        guard let kept else { return apply(Update(session: session, number: 0)) }
        // The page's rows may have come while the file was read.
        if list.draws, AgentPaneMetalPageBatch.shows(list.session, session: session) { return giveWhole() }
        show(kept, of: session)
        (colors, look) = (snapshots.colors, snapshots.look)
        giveWhole()
    }

    /// The view was given `rows`, kept from chat `session`'s last opening, by the launch itself.
    func show(_ rows: [AgentPaneMetalPageRow], of session: String) {
        guard !AgentPaneMetalPageBatch.shows(list.session, session: session) || !list.draws else { return }
        let wrapped = list.wrapped
        list = AgentPaneMetalPageList(session: session, rows: rows, inks: snapshots.inks)
        list.wrapped = wrapped
        paints = snapshots.paints(for: session)
        (given, find, notes, go, goesOn) = (true, .closed, .none, nil, false)
    }

    /// The view goes on drawing what it has: the page's list `number` starts under the row the reader is on, `place` (a page
    /// loads a chat from its end). It is given again once it has that row.
    func hold(_ place: AgentPaneScrollAnchor, list number: Int) {
        guard list.number == number else { return }
        given = false
        wanted = place
        // Its older rows may have come since it was given.
        if reaches { giveWhole() }
    }

    /// The view takes the page's list as it is.
    func release() {
        wanted = nil
        if !given, list.draws { giveWhole() }
    }

    private var reaches: Bool {
        wanted.map { AgentPaneMetalPlace.find($0, among: list.rows.map(\.made)) != .notYet } ?? true
    }

    private func giveWhole() {
        given = true
        wanted = nil
        (finds, comments, repaints) = (true, true, true)
        equations = snapshots.equations.layouts
        let whole = list.whole
        send(.reset(whole.items, images: whole.images), rows: list.rows)
    }

    private func send(_ change: AgentPaneMetalFeed.Change, rows: [AgentPaneMetalPageRow]) {
        apply(Update(session: list.session, number: list.number, change: change,
                     asks: Set(rows.lazy.filter { $0.asks == true }.map(\.id)), rows: Self.made(rows), since: list.rows.last { $0.since != nil }?.id, sent: sent, goesOn: goesOn, find: finds ? find : nil, colors: colors, look: look,
                     paints: repaints ? paints : nil, notes: comments ? notes : nil, go: go, equations: equations))
        (sent, finds, comments, repaints, go, colors, look, equations) = (false, false, false, false, nil, [], nil, [:])
        toldGoesOn = goesOn
    }

    static func made(_ rows: [AgentPaneMetalPageRow]) -> [String: AgentPaneMetalPlace.Row] {
        Dictionary(rows.compactMap { row in row.made.map { (row.id, $0) } }) { $1 }
    }

    // MARK: The reader's presses

    /// The page's action for a control on row `id` (``AgentPaneMetalPageList/action(_:on:)``).
    func action(_ verb: String, on id: String) -> String? { list.action(verb, on: id) }

    /// ``AgentPaneMetalPageList/opens(_:on:withOption:)``.
    func opens(_ button: String, on id: String, withOption: Bool) -> Bool { list.opens(button, on: id, withOption: withOption) }

    /// Wrap lines on message `id`'s code card `card`: the app's own, which the page's row beside it does
    /// not follow.
    func wrap(_ id: String, card: Int) {
        let ops = list.wrap(id, card: card)
        if given, !ops.isEmpty { send(.ops(ops, kept: id), rows: []) }
    }

    /// All of what the call of row `id` printed, of which the view may have only the end.
    func output(of id: String) -> String? { list.rows.first { $0.id == id }?.text }

    /// Show all, or Show less, on search or output `id`: the app's own too, but for the action it gives back, the page's.
    func unfold(_ id: String) -> String? {
        if let page = list.action("unfold", on: id) { return page }
        let ops = list.unfold(id)
        if given, !ops.isEmpty { send(.ops(ops, kept: id), rows: []) }
        return nil
    }

    /// Raw on output `id`: the app's own.
    func turn(_ id: String) {
        let ops = list.turn(id)
        if given, !ops.isEmpty { send(.ops(ops, kept: id), rows: []) }
    }
}

private nonisolated extension AgentPaneMetalRecords.Op {
    var isText: Bool { switch self { case .text, .leaves, .ink: true; default: false } }
}
#endif
