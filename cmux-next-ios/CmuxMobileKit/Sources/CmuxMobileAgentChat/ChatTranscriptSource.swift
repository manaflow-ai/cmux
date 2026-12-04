#if os(iOS)
import CmuxMobileDesign
import Foundation

/// What a transcript list (`ChatTranscriptList`) shows: an agent chat's turns, or one subagent's
/// transcript as a turn. Read inside the list's observation, so a change to what it reads
/// reloads the list (once per frame: the store applies records per frame).
@MainActor
struct ChatTranscriptSource {
    /// The turns, oldest first.
    var turns: () -> [AgentTurn]
    /// The turn streaming now, or nil.
    var runningTurn: () -> String?
    /// An agent chat's history: older pages load as the reader nears the top, and turns past the
    /// window go to disk. A subagent's transcript holds what the store holds.
    var pagesHistory: Bool
    var mode: ChatTranscriptBuilder.Mode
    /// A subagent transcript's first and last rows (its parent, its state), or nil. No parent
    /// row while older items wait on disk: the transcript's top is not its start yet.
    var frame: () -> (parent: String?, footer: SubagentFooter?)? = { nil }
    /// The turn's rows kept by what changed (nil: `AgentTurn.rows`).
    var turnRows: ((AgentTurn) -> [TurnRow])?
    /// A subagent's older items on disk (`SubagentWindow`), read back as the reader nears the
    /// top; nil for a chat, whose history pages through the store (`pagesHistory`).
    var earlier: Earlier?

    /// A subagent's reader window (MEM-CAP): its newer rows on disk while the reader is far above
    /// them. Nil for a chat, whose window the list keeps through the store.
    var newer: Newer?

    struct Newer {
        /// The rows shown end at the newest one (no reader's window hides it).
        var showsNewest: () -> Bool
        /// Reads the newer page on disk back below the rows shown.
        var load: () -> Void
        /// Keeps the window around the row being read (a `TurnRow` id) with at least `above` and
        /// `below` rows on each side.
        var keep: (_ reading: String, _ above: Int, _ below: Int) -> Void
        /// Moves the window to the newest rows (Jump to the end); false while an older page is on
        /// its way back.
        var showNewest: () async -> Bool
        /// Changes with the rows held (in memory and on disk): the window is kept again after one.
        var held: () -> Int
    }

    /// The older rows' paging, in ``PagedList``'s terms: a `.up` list over this source takes
    /// `edge` as its older edge and `load` as its `loadMore`, with no other change.
    struct Earlier {
        /// Older items wait on disk and none is on its way back.
        var canLoad: () -> Bool
        /// Reads the newest page on disk back in front of the rows.
        var load: () -> Void
        /// The older edge: `.more` (on disk), `.loading` (a page on its way back) or `.end`.
        var edge: () -> PagedListEdge = { .end }
    }

    /// An agent chat: the store's turns, or the reader's window of them while newer turns wait on
    /// disk (`AgentChatStore.shownTurns`; the newest turn, running or not, is not shown then).
    static func chat(_ store: AgentChatStore) -> ChatTranscriptSource {
        ChatTranscriptSource(turns: { [unowned store] in store.shownTurns },
                             runningTurn: { [unowned store] in
                                 store.isRunning && store.showsNewest ? store.turns.last?.id : nil
                             },
                             pagesHistory: true, mode: .chat)
    }

    /// The subagent `id`'s transcript (`AgentSubagent.asTurn`); none once the store no longer
    /// has it. Its footer says "Mac offline" only once the Mac has been out of reach for
    /// `offlineQuiet`'s bound (the shared ``QuietStatusGate/threshold``), so a blip on a phone
    /// network keeps the subagent's own line.
    static func subagent(_ id: String, store: AgentChatStore,
                         offlineQuiet: QuietStatusGate = QuietStatusGate()) -> ChatTranscriptSource {
        // An append makes the rows it changed, not the transcript's (SUB-6).
        let memo = SubagentRowsMemo()
        // While a reader's window hides its newest rows (`AgentChatStore.keepSubagentWindow`) the
        // transcript shows the window: no state footer, nothing running at its bottom.
        return ChatTranscriptSource(turns: { [unowned store] in
                                        store.subagentShown(id).map { [turn(of: $0, startShown: store.subagentItemsOnDisk(id) == 0)] } ?? []
                                    },
                             runningTurn: { [unowned store] in
                                 store.subagent(id).flatMap {
                                     $0.state == .running && store.subagentShowsNewest(id) ? turn(of: $0).id : nil
                                 }
                             },
                             pagesHistory: false, mode: .subagent,
                             frame: { [unowned store] in
                                 guard let agent = store.subagent(id) else { return nil }
                                 let parent = agent.parent.flatMap { store.subagent($0)?.name } ?? store.summary.name
                                 // The store reads its Mac's reach live; the gate holds the line for the bound.
                                 let offline = store.isOffline
                                 offlineQuiet.update(down: offline)
                                 return (store.subagentItemsOnDisk(id) == 0 ? parent : nil,
                                         store.subagentShowsNewest(id)
                                             ? SubagentFooter(agent, offline: offline, quietStatus: offlineQuiet) : nil)
                             },
                             turnRows: { [unowned store] turn in
                                 store.subagentShown(id).map { memo.rows(for: $0).rows } ?? turn.rows
                             },
                             earlier: Earlier(canLoad: { [unowned store] in store.subagentCanLoadEarlier(id) },
                                              load: { [unowned store] in store.loadEarlierSubagentItems(id) },
                                              edge: { [unowned store] in store.subagentOlderEdge(id) }),
                             newer: Newer(showsNewest: { [unowned store] in store.subagentShowsNewest(id) },
                                          load: { [unowned store] in store.loadNewerSubagentItems(id) },
                                          keep: { [unowned store] reading, above, below in
                                              store.keepSubagentWindow(id, reading: reading, above: above, below: below)
                                          },
                                          showNewest: { [unowned store] in await store.showNewestSubagentItems(id) },
                                          held: { [unowned store] in
                                              (store.subagent(id)?.items.count ?? 0) &+ store.subagentItemsOnDisk(id) &* 7919
                                                  &+ store.subagentNewerItemsOnDisk(id) &* 104_729
                                          }))
    }

    /// A subagent's transcript as a turn: its task is the prompt (none without a task, nor while
    /// its start is on disk: the prompt row is drawn once the oldest page is back).
    static func turn(of agent: AgentSubagent, startShown: Bool = true) -> AgentTurn {
        var turn = agent.asTurn
        if agent.task == nil || !startShown { turn.prompt = "" }
        return turn
    }
}
#endif
