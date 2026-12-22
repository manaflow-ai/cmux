import CmuxMetalTranscriptCore
import CmuxNextCompat
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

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
        /// The pack icons in it, for the view's atlas.
        var icons: Set<String> = []
        /// When it was made, off the main thread.
        var made = Date()
    }

    private let snapshots: AgentPaneMetalRowSnapshots
    private let apply: @Sendable (Update) -> Void
    private var list = AgentPaneMetalPageList()
    /// Whether the view was given the whole of ``list``: only then do its later changes mean anything there.
    private var given = false

    init(snapshots: AgentPaneMetalRowSnapshots, apply: @escaping @Sendable (Update) -> Void) {
        self.snapshots = snapshots
        self.apply = apply
    }

    /// Takes one post. True when it does not follow the last one, and the page should send its whole list again.
    /// `keeps`: the chat's rows may be kept for its next opening (never an incognito chat's).
    func take(_ post: String, keeps: Bool) -> Bool {
        guard let batch = try? JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(post.utf8)) else {
            assertionFailure("the page's rows do not read")
            return false
        }
        if batch.g != list.number || batch.s != list.session { given = false }
        switch list.take(batch) {
        case .lost: return true
        case .waits: return false
        case .ops(let ops):
            if given {
                if !ops.isEmpty { send(.ops(ops), icons: Self.icons(batch.ops.lazy.flatMap { $0.rows ?? [] })) }
            } else if list.draws {
                // A page that just loaded has no rows yet: what the view shows of the chat stays until it has.
                giveWhole()
            }
            if keeps, list.draws { snapshots.keep(list.rows, for: list.session, streaming: ops.allSatisfy(\.isText)) }
            return false
        }
    }

    /// Chat `session` opened in the pane: the page's list when it is already of that chat, else the rows kept from its last
    /// opening (`kept`, else in memory or on disk), else a change of nil.
    func open(_ session: String) async {
        if list.draws, AgentPaneMetalPageBatch.shows(list.session, session: session) { return giveWhole() }
        guard let kept = await snapshots.rows(for: session) else {
            return apply(Update(session: session, number: 0))
        }
        // The page's rows may have come while the file was read.
        if list.draws, AgentPaneMetalPageBatch.shows(list.session, session: session) { return giveWhole() }
        show(kept, of: session)
        giveWhole()
    }

    /// The view was given `rows`, kept from chat `session`'s last opening, by the launch itself.
    func show(_ rows: [AgentPaneMetalPageRow], of session: String) {
        guard !AgentPaneMetalPageBatch.shows(list.session, session: session) || !list.draws else { return }
        let wrapped = list.wrapped
        list = AgentPaneMetalPageList(session: session, rows: rows)
        list.wrapped = wrapped
        given = true
    }

    private func giveWhole() {
        given = true
        let whole = list.whole
        send(.reset(whole.items, images: whole.images), icons: Self.icons(list.rows))
    }

    private func send(_ change: AgentPaneMetalFeed.Change, icons: Set<String>) {
        apply(Update(session: list.session, number: list.number, change: change, icons: icons))
    }

    static func icons(_ rows: some Sequence<AgentPaneMetalPageRow>) -> Set<String> {
        rows.reduce(into: []) { icons, row in
            if let icon = row.icon { icons.insert(icon) }
            for button in row.buttons ?? [] { if let icon = button.icon { icons.insert(icon) } }
        }
    }

    // MARK: The reader's presses

    /// The page's action for a control on row `id` (``AgentPaneMetalPageList/action(_:on:)``).
    func action(_ verb: String, on id: String) -> String? { list.action(verb, on: id) }

    /// Wrap lines on row `id`: the app's own, which the page's row beside it does not follow.
    func wrap(_ id: String) {
        let ops = list.wrap(id)
        if given, !ops.isEmpty { send(.ops(ops, kept: id), icons: []) }
    }
}

private extension AgentPaneMetalRecords.Op {
    var isText: Bool { if case .text = self { true } else { false } }
}
#endif
