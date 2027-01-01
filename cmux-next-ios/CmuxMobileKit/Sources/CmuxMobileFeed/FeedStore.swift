import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Observation
import OSLog

#if DEBUG
private let feedChurnLog = Logger(subsystem: "dev.cmux.mobile", category: "feed-churn")
#endif

/// One Feed event: something an agent did or needs, from any workspace and tab.
public struct FeedItem: Identifiable, Hashable, Sendable, Codable {
    public enum Kind: Hashable, Sendable, Codable {
        /// A normal agent reply; Reply sends a new prompt into that tab.
        case response
        case question(AgentQuestion)
        case permission(ACPPermissionRequest)
        case finished
        case failed
        /// A terminal agent (Codex, Claude Code in a terminal tab) waits for the
        /// person: an approval or a question in its TUI. It is answered in the
        /// terminal, so the item opens the tab instead of answering inline.
        case needsInput
    }

    /// The message this event answers, shown as an iMessage-style quote bubble.
    public struct Quote: Hashable, Sendable, Codable {
        public enum Author: Hashable, Sendable, Codable { case you, agent }
        public var text: String
        public var author: Author

        public init(_ text: String, author: Author = .you) {
            self.text = text
            self.author = author
        }
    }

    public var id: String
    public var kind: Kind
    public var workspaceID: String
    public var tabID: String
    public var agentName: String
    public var harness: String
    public var workspaceTitle: String
    /// The tab the agent runs in, as the Mac names it ("Fix login redirect"); empty when unknown.
    public var tabTitle = ""
    public var markdown: String
    public var quote: Quote?
    public var createdAt: Date
    public var isRead = false
    /// Marked done (swipe): hidden from the Feed like an archived mail.
    public var isDone = false
    /// Set once answered inline (question, permission) or replied to.
    public var resolution: String?
    public var replies: [String] = []
    /// The Mac refused the inline answer (shown under the card; the ask stays open).
    public var error: String?
    /// Bumps with each inline answer, so a late refusal never reverts a newer answer.
    public var attempt = 0
    /// An answer on its way that is not decided yet ("Sending…"):
    /// the card shows it instead of its buttons, and never claims "Allowed"
    /// before the signed answer went out (review m10).
    public var pending: String?
    /// The event came from a terminal tab (a terminal agent's notification):
    /// opening it shows the terminal, and it takes no inline reply.
    public var opensTerminal = false
    /// The Mac whose agent sent the event: answers, replies and opens go to
    /// that Mac's link, never the chosen one's (nil: mock content, old archives).
    public var macID: String?
    /// The page the event opens instead of a chat: a request of the Mac app's own Feed (a PR
    /// held for trial, `MacNeedsYouFeed`), answered there, not in a chat or a terminal.
    public var link: URL?

    public init(
        id: String, kind: Kind, workspaceID: String, tabID: String, agentName: String, harness: String,
        workspaceTitle: String, markdown: String, quote: Quote?, createdAt: Date
    ) {
        self.id = id
        self.kind = kind
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.agentName = agentName
        self.harness = harness
        self.workspaceTitle = workspaceTitle
        self.markdown = markdown
        self.quote = quote
        self.createdAt = createdAt
    }

    /// The card takes a typed reply: a chat's events, and a terminal agent's
    /// finished turn (typed into that terminal). A terminal agent's question,
    /// approval or error is handled in the terminal (after an error the agent
    /// may still be working).
    public var takesReply: Bool {
        !opensTerminal || kind == .response || kind == .finished
    }

    /// Where it happened: "api-server › Fix login redirect", or the workspace alone when the tab
    /// is unnamed or only repeats the agent's name.
    public var place: String {
        let tab = tabTitle.trimmingCharacters(in: .whitespaces)
        let repeats = [agentName, harness, workspaceTitle].contains { $0.caseInsensitiveCompare(tab) == .orderedSame }
        guard !tab.isEmpty, !repeats else { return workspaceTitle }
        return workspaceTitle.isEmpty ? tab : "\(workspaceTitle) › \(tab)"
    }

    public var needsYou: Bool {
        guard resolution == nil else { return false }
        switch kind {
        case .question(let question): return question.isPending
        case .permission, .needsInput: return true
        default: return false
        }
    }
}

public enum FeedFilter: String, CaseIterable, Hashable, Sendable {
    case all = "All", needsYou = "Needs you", finished = "Finished", errors = "Errors"

    func matches(_ item: FeedItem) -> Bool {
        switch self {
        case .all: true
        case .needsYou: item.needsYou
        case .finished: item.kind == .finished || item.kind == .response
        case .errors: item.kind == .failed
        }
    }
}

/// Where inline answers go (the live acpmux hub). Without one, an answer
/// fails visibly; only DEBUG mock content answers locally.
@MainActor
public protocol FeedActions: AnyObject {
    /// Re-reads the Mac's sessions and open asks (pull to refresh).
    func refresh() async throws
    func answer(_ item: FeedItem, question: AgentQuestion, with answer: AgentQuestionAnswer) async throws
    func respond(_ item: FeedItem, request: ACPPermissionRequest, option: ACPPermissionOption) async throws
    /// Declines a question: the one reply a phone can always send.
    func decline(_ item: FeedItem, question: AgentQuestion) async throws
    /// Display copy for a refused answer.
    func message(for error: any Error) -> String
    /// The ask was already answered (on the Mac or another device): the card closes
    /// instead of reopening with the Mac's raw "no pending permission".
    func isAlreadyAnswered(_ error: any Error) -> Bool
}

public extension FeedActions {
    func isAlreadyAnswered(_ error: any Error) -> Bool { false }
}

/// The Feed's state: newest first. Empty until `CmuxMobileLive` fills it with
/// events from acpmux `_acpmux/watch`; sample items only in DEBUG builds with
/// mock content on.
@MainActor
@Observable
public final class FeedStore {
    @ObservationIgnored public weak var actions: (any FeedActions)?
    public static let shared = FeedStore(
        items: FeedStore.initialItems(mockContentEnabled: DeveloperOptions.mockContentEnabled),
        answersLocally: DeveloperOptions.mockContentEnabled,
        readMarks: .standard
    )
    /// DEBUG mock content only: with no Mac behind the Feed, answers apply
    /// locally. Otherwise an answer with no `actions` fails on the item.
    @ObservationIgnored public let answersLocally: Bool
    /// Why the last pull to refresh failed (nil after a good one).
    public private(set) var refreshError: String?

    /// Shown on an item answered while no Mac is connected.
    public static let notConnectedMessage = "Not connected to your Mac. Nothing was sent."
    /// A pull to refresh with no Mac connected: nothing was being sent, so it doesn't say so (I37).
    public static let notConnectedRefreshMessage = "Not connected to your Mac."

    /// The Feed before live data: sample items only with mock content on (DEBUG).
    static func initialItems(mockContentEnabled: Bool) -> [FeedItem] {
        #if DEBUG
        if mockContentEnabled {
            let now = Date()
            // `-cmux-mobile-feed-marks`: one short row per kind of sender first, for screenshots of the avatars.
            let marks = CommandLine.arguments.contains("-cmux-mobile-feed-marks") ? FeedStore.markSamples(now: now) : []
            return marks + FeedStore.mockItems(now: now)
        }
        #endif
        return []
    }

    public private(set) var items: [FeedItem] {
        didSet {
            // Inside `batch`: lookups stay right, the derived work waits for the batch's end.
            if batchDepth > 0 {
                itemIndexStale = true
                return
            }
            itemsChanged(from: oldValue)
        }
    }

    /// Runs `body`'s writes as one change: the comparison, read marks, derived lists and
    /// `onItemsChange` run once at its end, not once per upsert, remove or resolve. A ledger
    /// read on a busy Mac writes many items at once, and each write ran all of them.
    public func batch(_ body: () -> Void) {
        if batchDepth == 0 { batchStart = items }
        batchDepth += 1
        body()
        batchDepth -= 1
        guard batchDepth == 0, let start = batchStart else { return }
        batchStart = nil
        itemsChanged(from: start)
    }

    @ObservationIgnored private var batchDepth = 0
    @ObservationIgnored private var batchStart: [FeedItem]?
    /// Item changes that ran the derived work (tests: once per batch).
    @ObservationIgnored public private(set) var derivedRuns = 0

    /// What follows a change of `items` (once per write, or once per `batch`).
    private func itemsChanged(from oldValue: [FeedItem]) {
        guard items != oldValue else { return }
        // Events read before (this launch or an earlier one) stay read when the Mac
        // reports them again.
        if items.contains(where: { !$0.isRead && readSet.contains($0.id) }) {
            items = items.map { item in
                var item = item
                if readSet.contains(item.id) { item.isRead = true }
                return item
            }
            return
        }
        // A done event that left the window stays done when the Mac reports it again.
        if !evictedDoneSet.isEmpty, items.contains(where: { !$0.isDone && evictedDoneSet.contains($0.id) }) {
            items = items.map { item in
                var item = item
                if evictedDoneSet.contains(item.id) { item.isDone = true }
                return item
            }
            return
        }
        reindex()
        recordReadMarks()
        #if DEBUG
        if FeedStressRig.shared.config.logsChurn { FeedStore.logChange(from: oldValue, to: items) }
        #endif
        scheduleDerived()
    }

    /// Runs the derived pass later (live mode: at the next display frame), so every Feed write of
    /// a frame (a ledger read, a tree change, a Needs You set, a notification, an answer) shares
    /// one pass: the screen shows one state a frame. Nil: at once (tests, previews, mock mode).
    @ObservationIgnored public var derivedScheduler: (@MainActor (@escaping @MainActor () -> Void) -> Void)?
    @ObservationIgnored private var derivedScheduled = false

    private func scheduleDerived() {
        guard let derivedScheduler else {
            derivedPass()
            return
        }
        guard !derivedScheduled else { return }
        derivedScheduled = true
        derivedScheduler { [weak self] in self?.flushDerived() }
    }

    /// Runs a scheduled derived pass now (the frame came, or a caller reads the lists at once).
    public func flushDerived() {
        guard derivedScheduled else { return }
        derivedScheduled = false
        derivedPass()
    }

    /// The filtered list, the counts and `onItemsChange`: once per frame's changes.
    // perf-hot: 1/frame feed-derived-pass
    private func derivedPass() {
        derivedRuns += 1
        refreshDerived()
        onItemsChange?(items)
    }

    /// How many events the Feed holds in memory: the newest, plus any open ask
    /// older than them (an ask is never dropped while it waits for an answer).
    /// The Mac's own ledger keeps 256 terminal events and the archive saves 200,
    /// so the window only bounds what a long-running app collects live.
    public static let memoryLimit = 500
    /// Done flags of events dropped from the window, newest last: the Mac
    /// re-reports its ledger, and a done event it brings back stays hidden.
    static let evictedDoneLimit = 1000
    @ObservationIgnored private var evictedDoneIDs: [String] = [] {
        didSet { evictedDoneSet = Set(evictedDoneIDs) }
    }
    @ObservationIgnored private var evictedDoneSet: Set<String> = []

    /// The most events the Feed holds in memory, however far back the person reads (MEM-CAP): the
    /// 500-event window plus as many rows again of history around the reader. Reading older rows
    /// past it (`loadOlder`) sends the newest to disk, and reading back toward the top (`loadNewer`)
    /// sends the oldest back; open asks are kept on top of it. Twice the window: a reader deep in
    /// history keeps a full window's worth on each side of where they read (a page is 100 rows,
    /// the list asks for the next 30 rows ahead), and 1,000 events of a few KB each stay a few MB.
    public static let memoryCap = 1000
    /// The window now: `memoryLimit`, raised to `memoryCap` while the person reads rows brought back
    /// from the spill (`loadOlder`), back to `memoryLimit` when they return to the top (`restoreWindow`).
    @ObservationIgnored private var windowLimit = FeedStore.memoryLimit
    /// How far back from the Feed's newest a filtered Feed reads older events, as the shipped Feed
    /// did (a filter with few matches reaches its end at once). Its window slides as the whole Feed's
    /// does (`loadOlder`), so it holds at most `memoryCap` rows on the way.
    public static let filteredReachLimit = 2000
    /// How many events lie from the Feed's newest to where a filter has read: the window's end, or
    /// the scan's (`scanOlder`).
    var filteredDepth: Int { items.count - items.count(where: { scannedIDs.contains($0.id) }) + newerOnDisk + scanRows }
    /// A filter with few matches looks further back than the window can slide (`scanOlder`): its
    /// matches, read from the older spill without taking them off disk, sit in `items` below the
    /// window (the shipped Feed held every event; a filter showed its matches as far back).
    @ObservationIgnored private(set) var scannedIDs: Set<String> = []
    /// Scanned rows the person changed (a read, Done): their change goes with them when they leave.
    @ObservationIgnored private var scanTouched: Set<String> = []
    /// How many rows from the older spill's top the scan has read.
    @ObservationIgnored private var scanRows = 0
    /// What a memory warning trims the Feed to (`relieveMemoryPressure`).
    public static let pressureLimit = 100
    /// Where events that leave the window go, while the app runs: scrolling to the end brings
    /// them back a page at a time (`loadOlder`). Nil keeps the old behavior: they are dropped.
    @ObservationIgnored private var spill: RowSpill<FeedItem>?
    /// Whether events leave memory for disk (MEM-CAP): with no spill the Feed is the shipped one.
    var spills: Bool { spill != nil }
    /// Events in the spill (an estimate once the spill's own cap dropped pages): a Feed with
    /// some has more below its last row.
    public private(set) var olderOnDisk = 0
    /// Ids in the spill: the Mac re-reports its ledger on every tree change, and an event the
    /// window already spilled is not written again.
    @ObservationIgnored private var spilledIDs: Set<String> = []
    /// Spilled events the source withdrew (`remove`): they do not come back.
    @ObservationIgnored private var removedWhileSpilled: Set<String> = []
    /// Events a page read back from disk brought into the window (`loadOlderPage`), until the list
    /// takes them (`takeReadBack`): old events, never new ones, though the list never showed them.
    @ObservationIgnored private var readBackIDs: Set<String> = []
    /// Mark All as Read covered every event up to then, the spilled ones too.
    @ObservationIgnored private var allReadThrough: Date?
    public private(set) var isLoadingOlder = false

    /// Where the events newer than the window go while the person reads deep in history
    /// (`loadOlderPage` past `memoryCap`): a second stack beside `spill`, its top the events just
    /// above the window, so `loadNewer` reads them back nearest first. Past its cap a spill deletes
    /// its first pushed pages, which here are the Feed's newest events: its cap (`useSpill`) is twice
    /// the older spill's plus `memoryCap`, room for every row the older spill and the window can
    /// hand it (live events wait in `arrivals`, never here). Should it still trip, the stack reads
    /// back empty and `popNewer` goes on to the arrivals.
    @ObservationIgnored private var newerSpill: RowSpill<FeedItem>?
    /// Rows in `newerSpill` (an estimate once its cap dropped pages).
    @ObservationIgnored private var newerSpillCount = 0
    /// Ids in `newerSpill`: a re-reported event already there is not put back in the window.
    @ObservationIgnored private var newerSpilledIDs: Set<String> = []
    /// Events that arrived while newer events were on disk, oldest first: they are newer than every
    /// event on disk, so they come back after `newerSpill` is empty. Full pages wait on disk
    /// (`arrivalPages`, oldest first); fewer than a page wait here.
    @ObservationIgnored private var arrivals: [FeedItem] = []
    @ObservationIgnored private var arrivalPages: [(spill: RowSpill<FeedItem>, ids: [String], oldest: Date, newest: Date)] = []
    /// The newest arrival: a later one must be newer, or it is a stray.
    @ObservationIgnored private var lastArrivalAt: Date?
    /// The oldest event on `newerSpill` (the last pushed, or the newest of the last page read back):
    /// a row dropped from the window's top must be older, or the stack's order breaks.
    @ObservationIgnored private var newerFloor: Date?
    /// The newest event on `newerSpill`.
    @ObservationIgnored private var newerCeiling: Date?
    /// Events above the window that fit neither stack: older than something already waiting there (a
    /// kept row the window slid past and then released, an event the Mac reports late at its own
    /// time). Newest first, in memory (few), each merged back with the page whose time range holds it.
    @ObservationIgnored private var strays: [FeedItem] = []
    @ObservationIgnored private var strayIDs: Set<String> = []
    /// The latest copy of events away from memory (on disk above the window, or held by a return)
    /// the source changed meanwhile (a full reply read, a resolution): applied as they come back.
    /// At most `awayUpdatesLimit`, oldest dropped (the Mac re-reports what it still has).
    @ObservationIgnored private var awayUpdates: [String: FeedItem] = [:]
    @ObservationIgnored private var awayUpdateOrder: [String] = []
    static let awayUpdatesLimit = 100
    /// While the reader is deep (newer events on disk) the Feed's newest `headLimit` events stay in
    /// memory too, apart from the window: taken as the window first leaves the top, with each live
    /// arrival added. A jump to the top shows them at once (`showHead`), so the pill and the status
    /// bar scroll to the newest as at any depth; the archive saves them (the true newest, as it does
    /// at the top). They count against `memoryCap` (the window slides at `slideCap`).
    @ObservationIgnored private var head: [FeedItem] = [] { didSet { headIDs = Set(head.map(\.id)) } }
    @ObservationIgnored private var headIDs: Set<String> = []
    /// The head changed while the window did not (a live event while deep): live mode saves the
    /// archive then (`newestRows`), as it does on every change at the top.
    @ObservationIgnored public var onHeadChange: (@MainActor () -> Void)?
    /// The newest events the archive keeps: as many as the head holds.
    public static let headLimit = FeedArchive.limit
    /// The window's own bound while it slides: the cap less the head's share.
    public static let slideCap = FeedStore.memoryCap - FeedStore.headLimit
    /// The head's rows a jump put above the window (`showHead`): in the window until the return to
    /// the newest is in, never held above it as arrivals.
    @ObservationIgnored private(set) var headShownIDs: Set<String> = []
    /// The head is in the window (a jump from deep put it there): the list's top is the Feed's top.
    public var showsHead: Bool { !headShownIDs.isEmpty }
    /// Strays that came as live events (a Mac whose clock runs behind): new to the person.
    @ObservationIgnored private var newStrayIDs: Set<String> = []
    /// A live event is being written (`insert`): one that waits above the window is new.
    @ObservationIgnored private var writingLive = false
    /// Bumped whenever what waits above the window is thrown away (`discardNewer`): a page read
    /// before that never lands after it.
    @ObservationIgnored private var newerGeneration = 0
    /// Ids of `arrivals` and `arrivalPages`.
    @ObservationIgnored private var arrivalIDs: Set<String> = []
    /// Events newer than the window and not in memory: the newer spill's and the arrivals. A Feed with
    /// some has more above its first row (`loadNewer`).
    public private(set) var newerOnDisk = 0 {
        didSet {
            if (newerOnDisk > 0) != hasNewerOnDisk { hasNewerOnDisk = newerOnDisk > 0 }
            // Back at the newest without a jump (read up a page at a time): the head is in the window.
            if newerOnDisk == 0, headShownIDs.isEmpty, !head.isEmpty { head = [] }
        }
    }
    /// `newerOnDisk > 0`, observed apart: it changes only when the count crosses 0 (the list's
    /// update reads it, not each arrival's count).
    public private(set) var hasNewerOnDisk = false
    public private(set) var isLoadingNewer = false
    /// A return to the newest events (`restoreWindow` with newer events on disk) is running.
    @ObservationIgnored private var returningToNewest = false
    /// A memory warning came while an older page was read: handled as it lands.
    @ObservationIgnored private var pressureWaiting = false
    /// The person reached the top while a page load ran: the return runs when it ends.
    @ObservationIgnored private var wantsNewest = false
    /// Ids `returnToNewest` holds outside `items` while it runs: a re-report never re-arrives them.
    @ObservationIgnored private(set) var returningIDs: Set<String> = []
    /// The most rows `returnToNewest` held at once (`items` and the pages it gathered), for tests.
    @ObservationIgnored private(set) var returnPeakRows = 0

    /// An older event the window keeps: an open ask, one with an answer on its way or a refusal
    /// to show, and the one Undo can still bring back.
    private func keepsOutsideWindow(_ item: FeedItem) -> Bool {
        (item.needsYou && !item.isDone) || item.pending != nil || item.error != nil || item.id == lastDoneID
    }

    /// The newest `memoryLimit` events in Feed order, and every older event `keepsOutsideWindow`.
    /// Applied only where events arrive (`insert`, `mergeHistory`, `replaceAll`), never in the
    /// write of something the person did to one (an answer, a read, Done).
    ///
    /// `makesRoom` (deep in history, MEM-CAP): a row kept past `limit` (an open ask that came while
    /// the reader is deep, newer than every row) takes the place of the window's oldest other row,
    /// which goes to disk below: no open ask ever leaves memory, and the Feed holds no more than the
    /// cap. Off the cap (`makesRoom` false) the window is the shipped one: the newest `limit` events
    /// and every older event it keeps.
    private func windowed(_ all: [FeedItem], limit: Int? = nil, makesRoom: Bool = false) -> [FeedItem] {
        let limit = limit ?? windowLimit
        var kept: [FeedItem] = []
        kept.reserveCapacity(min(all.count, limit))
        var evictedDone: [String] = []
        var spilled: [FeedItem] = []
        // The window's other rows (newest first) that fit beside every row it keeps whatever its age.
        var room = makesRoom ? max(0, limit - all.count(where: keepsOutsideWindow)) : 0
        for (offset, item) in all.enumerated() {
            let fits: Bool
            if keepsOutsideWindow(item) {
                fits = true
            } else if makesRoom {
                fits = room > 0
                if fits { room -= 1 }
            } else {
                fits = offset < limit
            }
            if fits {
                kept.append(item)
            } else if item.isDone {
                evictedDone.append(item.id)
            } else if spill != nil, !spilledIDs.contains(item.id) {
                spilled.append(item)
            }
        }
        if let spill, !spilled.isEmpty {
            spilledIDs.formUnion(spilled.map(\.id))
            if !readBackIDs.isEmpty { readBackIDs.subtract(spilled.map(\.id)) }
            spill.push(spilled)
            olderOnDisk += spilled.count
            if scanRows > 0 { scanRows += spilled.count }
        }
        if !scannedIDs.isEmpty { scannedIDs.formIntersection(kept.map(\.id)) }
        recordEvictedDone(evictedDone)
        if !unseenNewIDs.isEmpty {
            let present = Set(kept.map(\.id))
            // An arrival waiting above the window, or a row the window sent up to disk, is still unseen.
            let unseen = unseenNewIDs.filter {
                present.contains($0) || arrivalIDs.contains($0) || newerSpilledIDs.contains($0) || strayIDs.contains($0)
            }
            if unseen != unseenNewIDs { unseenNewIDs = unseen }
        }
        return kept
    }

    /// Done flags of events that left memory, so the Mac's re-report brings them back done.
    private func recordEvictedDone(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let known = evictedDoneSet
        evictedDoneIDs = Array((evictedDoneIDs + ids.filter { !known.contains($0) }).suffix(Self.evictedDoneLimit))
    }

    /// The reader is deep in history and the Feed holds more than `limit` events: its newest
    /// (`rows` is newest first) go to `newerSpill`, nearest the window last pushed, and come back
    /// with `loadNewer`. Rows `keepsOutsideWindow` stay (an open ask never leaves memory).
    /// `keepingFrom`: the list's bound near the reader; no event at or older than it is dropped.
    private func droppingNewest(_ rows: [FeedItem], to limit: Int, keepingFrom anchor: Date? = nil) -> [FeedItem] {
        guard let newerSpill, rows.count > limit else { return rows }
        if newerOnDisk == 0, returningIDs.isEmpty, headShownIDs.isEmpty {
            head = Array(rows.lazy.filter(Self.isArchived).prefix(Self.headLimit))
        }
        var excess = rows.count - limit
        var kept: [FeedItem] = []
        kept.reserveCapacity(limit)
        var dropped: [FeedItem] = []
        var evictedDone: [String] = []
        for item in rows {
            guard excess > 0, !keepsOutsideWindow(item), anchor.map({ item.createdAt > $0 }) ?? true else {
                kept.append(item)
                continue
            }
            excess -= 1
            if item.isDone {
                evictedDone.append(item.id)
            } else if let floor = newerFloor, item.createdAt > floor {
                // Newer than rows already on the stack (a kept row the window slid past, now released).
                addStray(item)
            } else {
                dropped.append(item)
            }
        }
        if !dropped.isEmpty {
            let ids = dropped.map(\.id)
            newerSpilledIDs.formUnion(ids)
            if !readBackIDs.isEmpty { readBackIDs.subtract(ids) }
            // Oldest first: the row just above the window is the first `pop` brings back.
            newerSpill.push(dropped.reversed())
            if newerSpillCount == 0 { newerCeiling = dropped.first?.createdAt }
            newerFloor = dropped.last?.createdAt
            newerSpillCount += dropped.count
            newerOnDisk += dropped.count
        }
        recordEvictedDone(evictedDone)
        return kept
    }

    /// The oldest time of what waits above the window (the newer stack's floor, the oldest arrival or
    /// stray): every row newer than it belongs above the window, every older one in it.
    private var aboveWindowFloor: Date? {
        [newerFloor, arrivalPages.first?.oldest ?? arrivals.first?.createdAt, strays.last?.createdAt].compactMap { $0 }.min()
    }

    /// While newer events wait above the window, the window is not the Feed's top: an event newer
    /// than everything waiting comes with them (`arrivals`, counted for the "N new" pill) instead of
    /// landing above the reader; one between the window and the newest waiting is a stray (as is a
    /// window row that stopped being kept: an ask answered while the window slid past it); one
    /// already waiting is not brought back by a re-report. An open ask comes in at once (it never
    /// waits out of memory), and its copy above the window is skipped when that comes back.
    private func holdingNewer(_ next: [FeedItem]) -> [FeedItem] {
        guard newerOnDisk > 0 || !returningIDs.isEmpty else { return next }
        let floor = aboveWindowFloor
        // A jump put the head in the window: its rows, and anything newer than them, are the top.
        let headTop = headShownIDs.isEmpty ? nil : items.first { headShownIDs.contains($0.id) }?.createdAt
        var kept: [FeedItem] = []
        kept.reserveCapacity(next.count)
        for item in next {
            if headShownIDs.contains(item.id) || headTop.map({ item.createdAt >= $0 }) == true {
                kept.append(item)
                continue
            }
            if headIDs.contains(item.id), let index = head.firstIndex(where: { $0.id == item.id }) { head[index] = item }
            let away = newerSpilledIDs.contains(item.id) || arrivalIDs.contains(item.id) || strayIDs.contains(item.id)
                || returningIDs.contains(item.id)
            if keepsOutsideWindow(item) {
                if away { takeAway(item.id) }
                kept.append(item)
                continue
            }
            if itemIndex[item.id] != nil, !away {
                // In the window: it stays, unless it is newer than what waits above (released there).
                if let floor, item.createdAt > floor { addStray(item) } else { kept.append(item) }
                continue
            }
            if away {
                // A newer copy of one waiting in memory replaces it; one on disk or held by a return
                // is kept aside and applied when it comes back.
                if let index = arrivals.firstIndex(where: { $0.id == item.id }) {
                    arrivals[index] = item
                } else if let index = strays.firstIndex(where: { $0.id == item.id }) {
                    strays[index] = item
                } else if writingLive {
                    // A live change (a full reply read, a resolution); a history re-report is the same copy.
                    noteAwayUpdate(item)
                }
                continue
            }
            // Older than what waits above: the window's, as before (and with nothing waiting).
            guard let floor, item.createdAt > floor else {
                kept.append(item)
                continue
            }
            // Done before it left memory: it stays out (and comes back done). One on the older spill
            // (a return to the newest put it there) is not new either.
            if evictedDoneSet.contains(item.id) || spilledIDs.contains(item.id) { continue }
            // The source withdrew it while it was on disk, and now reports it again: it is back.
            removedWhileSpilled.remove(item.id)
            let waitingNewest = [newerCeiling, lastArrivalAt, strays.first?.createdAt].compactMap { $0 }.max()
            if let waitingNewest, item.createdAt <= waitingNewest {
                addStray(item, isNew: writingLive)
            } else {
                arrive(item)
            }
        }
        return kept
    }

    private func noteAwayUpdate(_ item: FeedItem) {
        if awayUpdates.updateValue(item, forKey: item.id) == nil { awayUpdateOrder.append(item.id) }
        guard awayUpdateOrder.count > Self.awayUpdatesLimit else { return }
        let gone = awayUpdateOrder.removeFirst()
        awayUpdates[gone] = nil
    }

    /// Rows read back with the most rows a page may bring (`room`): the newest (`newest` true) or
    /// oldest of `rows` that fit, and the rest.
    private func splitPage(_ rows: [FeedItem], room: Int, newest: Bool) -> (fit: [FeedItem], rest: [FeedItem]) {
        guard rows.count > room else { return (rows, []) }
        let sorted = rows.sorted { $0.createdAt > $1.createdAt }
        return newest ? (Array(sorted.prefix(room)), Array(sorted.dropFirst(room)))
            : (Array(sorted.suffix(room)), Array(sorted.dropLast(room)))
    }

    /// Rows of a newer page that did not fit go back above the window, nearest it first: live
    /// arrivals as strays (still new), the rest onto the newer stack, where they are the nearest.
    private func putBackNewer(_ rest: [FeedItem], arrived: Set<String>) {
        guard !rest.isEmpty, let newerSpill else { return }
        let onStack = rest.filter { !arrived.contains($0.id) }.sorted { $0.createdAt < $1.createdAt }
        for item in rest where arrived.contains(item.id) { addStray(item, isNew: true) }
        guard !onStack.isEmpty else { return }
        if newerSpillCount == 0 { newerCeiling = onStack.last?.createdAt }
        newerFloor = onStack.first?.createdAt
        newerSpill.push(onStack)
        newerSpilledIDs.formUnion(onStack.map(\.id))
        newerSpillCount += onStack.count
        newerOnDisk += onStack.count
    }

    /// A row above the window that fits neither stack (`strays`).
    private func addStray(_ item: FeedItem, isNew: Bool = false) {
        if isNew {
            newStrayIDs.insert(item.id)
            if !unseenNewIDs.contains(item.id) { unseenNewIDs.append(item.id) }
        }
        strayIDs.insert(item.id)
        strays.insert(item, at: strays.firstIndex { $0.createdAt <= item.createdAt } ?? strays.endIndex)
        newerOnDisk += 1
    }

    /// The strays no newer than `time` (all with nil), taken out to land with a page.
    private func takeStrays(upTo time: Date?) -> (rows: [FeedItem], new: Set<String>) {
        guard !strays.isEmpty else { return ([], []) }
        let taken = time.map { time in strays.filter { $0.createdAt <= time } } ?? strays
        guard !taken.isEmpty else { return ([], []) }
        let ids = Set(taken.map(\.id))
        strays.removeAll { ids.contains($0.id) }
        strayIDs.subtract(ids)
        let new = newStrayIDs.intersection(ids)
        newStrayIDs.subtract(ids)
        newerOnDisk = max(0, newerOnDisk - taken.count)
        return (taken, new)
    }

    /// `id` comes into memory by another way (an open ask re-reported): its copy waiting above the
    /// window goes (in memory) or is skipped when its page comes back (on disk: the window has it).
    private func takeAway(_ id: String) {
        if let index = arrivals.firstIndex(where: { $0.id == id }) {
            arrivals.remove(at: index)
            arrivalIDs.remove(id)
            newerOnDisk = max(0, newerOnDisk - 1)
        } else if let index = strays.firstIndex(where: { $0.id == id }) {
            strays.remove(at: index)
            strayIDs.remove(id)
            newerOnDisk = max(0, newerOnDisk - 1)
        }
        arrivalIDs.remove(id)
        newStrayIDs.remove(id)
        newerSpilledIDs.remove(id)
        returningIDs.remove(id)
    }

    /// An event newer than every event on disk above the window: it waits, and the pill counts it.
    private func arrive(_ item: FeedItem, isNew: Bool = true) {
        addToHead(item)
        arrivalIDs.insert(item.id)
        arrivals.append(item)
        lastArrivalAt = max(lastArrivalAt ?? item.createdAt, item.createdAt)
        newerOnDisk += 1
        if isNew, !unseenNewIDs.contains(item.id) { unseenNewIDs.append(item.id) }
        guard let newerSpill, arrivals.count >= newerSpill.pageSize else { return }
        // A full page goes to disk, in its own one-page stack beside the newer spill.
        let page = RowSpill<FeedItem>(directory: newerSpill.directory.deletingLastPathComponent()
            .appending(path: newerSpill.directory.lastPathComponent + ".arrivals-\(UUID().uuidString)", directoryHint: .isDirectory),
            pageSize: arrivals.count, maxRows: arrivals.count)
        page.push(arrivals)
        let times = arrivals.map(\.createdAt)
        arrivalPages.append((page, arrivals.map(\.id), times.min() ?? item.createdAt, times.max() ?? item.createdAt))
        arrivals = []
    }

    /// A newer copy of an event that is out of memory now (on disk above or below the window, or
    /// waiting above it): it comes back with the event, as the source's copies do (`readBack`), so the
    /// row shows as it would have had it stayed in memory. False for an event the Feed does not hold.
    @discardableResult
    public func updateAway(_ item: FeedItem) -> Bool {
        let id = item.id
        guard itemIndex[id] == nil else { return false }
        if headIDs.contains(id), let index = head.firstIndex(where: { $0.id == id }) { head[index] = item }
        if let index = arrivals.firstIndex(where: { $0.id == id }) {
            arrivals[index] = item
            return true
        }
        if let index = strays.firstIndex(where: { $0.id == id }) {
            strays[index] = item
            return true
        }
        guard spilledIDs.contains(id) || newerSpilledIDs.contains(id) || arrivalIDs.contains(id) || returningIDs.contains(id) else {
            return false
        }
        noteAwayUpdate(item)
        return true
    }

    /// A live event newer than the window while deep: the head keeps the newest `headLimit`.
    private func addToHead(_ item: FeedItem) {
        guard newerOnDisk > 0 || !head.isEmpty, Self.isArchived(item) else { return }
        head.removeAll { $0.id == item.id }
        head.insert(item, at: head.firstIndex { $0.createdAt <= item.createdAt } ?? head.endIndex)
        if head.count > Self.headLimit { head.removeLast(head.count - Self.headLimit) }
        onHeadChange?()
    }

    /// The rows `FeedArchive` saves (no asks: an open ask is the Mac's to report again). The head
    /// holds the newest of these, as many as the archive keeps, so a save while deep keeps exactly
    /// what the shipped Feed's did with every event in memory.
    static func isArchived(_ item: FeedItem) -> Bool {
        switch item.kind {
        case .response, .finished, .failed: true
        case .question, .permission, .needsInput: false
        }
    }

    /// The head as the Feed shows it now: what the person did to its rows since they were taken (a
    /// read, Mark All as Read, Done, a withdrawal) and the source's newer copies applied.
    /// `keepsDone`: done rows stay, marked done (the archive saves them as the shipped Feed did).
    func currentHead(keepsDone: Bool = false) -> [FeedItem] {
        head.compactMap { stored in
            guard !removedWhileSpilled.contains(stored.id) else { return nil }
            guard keepsDone || !evictedDoneSet.contains(stored.id) else { return nil }
            var item = stored
            if let update = awayUpdates[stored.id] {
                item = update
                item.isRead = stored.isRead || update.isRead
                item.isDone = stored.isDone
                item.resolution = stored.resolution ?? update.resolution
                item.replies = stored.replies
                item.pending = stored.pending ?? update.pending
                item.error = stored.error ?? update.error
                item.createdAt = stored.createdAt
                item.keepPlace(of: stored)
            }
            if evictedDoneSet.contains(item.id) { item.isDone = true }
            if item.isDone, !keepsDone { return nil }
            if readSet.contains(item.id) || allReadThrough.map({ item.createdAt <= $0 }) == true { item.isRead = true }
            return item
        }
    }

    /// What the archive is given to save (it keeps the newest `FeedArchive.limit` it can): the
    /// Feed's rows at the top; while deep the head (the newest the archive keeps, as they are now)
    /// and the window, as the shipped Feed gave every event it held.
    public var newestRows: [FeedItem] {
        guard newerOnDisk > 0, !head.isEmpty, headShownIDs.isEmpty else { return items }
        let ids = Set(items.map(\.id))
        return (currentHead(keepsDone: true).filter { !ids.contains($0.id) } + items).sorted { $0.createdAt > $1.createdAt }
    }

    /// A jump to the top from deep: the head goes into the window above it now, in this turn, so the
    /// list scrolls to the newest as it does at any depth (`FeedListController.scrollToTop`). The
    /// rest of the return to the newest runs once the jump lands (`restoreWindow`). False with no
    /// head to show (the list then scrolls to the window's top).
    @discardableResult
    public func showHead() -> Bool {
        guard newerOnDisk > 0, headShownIDs.isEmpty else { return !headShownIDs.isEmpty }
        let rows = currentHead().filter { itemIndex[$0.id] == nil }
        guard !rows.isEmpty else { return false }
        headShownIDs = Set(rows.map(\.id))
        // The head's arrivals are new; shown at the top, the pill's count clears as the jump lands.
        windowLimit = max(windowLimit, items.count + rows.count)
        setItems((rows + items).sorted { $0.createdAt > $1.createdAt }, holdingNewer: false)
        return true
    }

    /// Drops everything newer than the window that waits out of memory (a new spill, a replaced Feed).
    private func discardNewer() {
        newerSpill?.reset()
        for page in arrivalPages { page.spill.discard() }
        arrivalPages = []
        arrivals = []
        arrivalIDs = []
        newerSpilledIDs = []
        newerSpillCount = 0
        newerOnDisk = 0
        newerFloor = nil
        newerCeiling = nil
        lastArrivalAt = nil
        strays = []
        strayIDs = []
        newStrayIDs = []
        awayUpdates = [:]
        awayUpdateOrder = []
        // A return to the newest still running gathers for a Feed that is gone.
        returningIDs = []
        head = []
        headShownIDs = []
        wantsNewest = false
        newerGeneration += 1
    }

    /// Writes `next` only when it differs. The Mac re-reports the same
    /// history on every tree change (several a second while an agent works),
    /// and an in-place write (`items[i] = x`, `mutate`) notifies observers even
    /// when nothing changed: the Feed re-rendered and re-saved for nothing.
    /// The window and the evicted done flags apply before the comparison, so a
    /// re-reported history the window already dropped is no change at all.
    private func setItems(_ next: [FeedItem], holdingNewer holds: Bool = true) {
        var next = holds ? holdingNewer(next) : next
        if !evictedDoneSet.isEmpty {
            for index in next.indices where !next[index].isDone && evictedDoneSet.contains(next[index].id) {
                next[index].isDone = true
            }
        }
        // Deep in history (newer events on disk) the head shares the cap: the window keeps its bound.
        if next.count > windowLimit { next = windowed(next, makesRoom: newerOnDisk > 0) }
        if next != items { items = next }
    }

    // MARK: Spill

    /// What this Feed holds in memory, in bytes of its rows as JSON: the window, the spill's
    /// rows short of a page, and the ids of the events on disk. One store's own bytes, whatever
    /// else the process holds (tests and measurements). A new place the Feed keeps rows in memory
    /// must be counted here, or the memory checks stop seeing it.
    func residentBytes() -> Int {
        let encoder = JSONEncoder()
        let window = (try? encoder.encode(items))?.count ?? 0
        let waiting = spill.flatMap { try? encoder.encode($0.rowsInMemory()) }?.count ?? 0
        let newerWaiting = newerSpill.flatMap { try? encoder.encode($0.rowsInMemory()) }?.count ?? 0
        let arrived = (try? encoder.encode(arrivals + strays + head.filter { itemIndex[$0.id] == nil } + Array(awayUpdates.values)))?.count ?? 0
        let ids = spilledIDs.union(removedWhileSpilled).union(readBackIDs).union(newerSpilledIDs).union(arrivalIDs).union(strayIDs)
            .reduce(0) { $0 + $1.utf8.count }
        return window + waiting + newerWaiting + arrived + ids
    }

    /// Spills events that leave the window to `spill` (the account's, in Caches), starting
    /// empty: the spill only lives as long as this run of the Feed. Nil stops spilling.
    public func useSpill(_ spill: RowSpill<FeedItem>?) {
        self.spill?.reset()
        spill?.reset()
        self.spill = spill
        discardNewer()
        windowLimit = Self.memoryLimit
        // Beside the spill, not in it: a spill's reset deletes its whole folder.
        newerSpill = spill.map { spill in
            RowSpill(directory: spill.directory.deletingLastPathComponent()
                        .appending(path: spill.directory.lastPathComponent + ".newer", directoryHint: .isDirectory),
                     pageSize: spill.pageSize, maxRows: 2 * spill.maxRows + Self.memoryCap)
        }
        newerSpill?.reset()
        olderOnDisk = 0
        spilledIDs = []
        removedWhileSpilled = []
        readBackIDs = []
        allReadThrough = nil
        scannedIDs = []
        scanTouched = []
        scanRows = 0
    }

    /// Every row this Feed holds in memory: the window, the head's rows not in it, the arrivals and
    /// strays waiting above it (tests: MEM-CAP's bound).
    func rowsHeld() -> Int {
        // Each event once: a jump's head puts arrivals and strays in the window while they still wait.
        items.count + head.count(where: { itemIndex[$0.id] == nil && !arrivalIDs.contains($0.id) && !strayIDs.contains($0.id) })
            + arrivals.count(where: { itemIndex[$0.id] == nil }) + strays.count(where: { itemIndex[$0.id] == nil })
    }

    /// The events read back from disk since the last call (the "N new" pill never counts them).
    func takeReadBack() -> Set<String> {
        defer { readBackIDs = [] }
        return readBackIDs
    }

    /// Whether the next older page fits under the cap without sliding the window (the list may ask
    /// for it while its own rows wait for rest: nothing above the reader leaves).
    public var olderPageFits: Bool {
        items.count + (spill?.pageSize ?? 100) <= Self.slideCap
    }

    /// The person reached the end of the Feed: the newest page of spilled events comes back
    /// from disk, read off the main thread, and the window grows to hold it, then slides.
    ///
    /// `slides` false: the window does not slide; it reads back up to the cap and stops there, as a
    /// filtered Feed does (tests).
    ///
    /// `keepingFrom`: the time of a row a little above the reader's first row (the list's): the slide
    /// drops no event at or older than it, so the reader's rows never leave. A page that does not fit
    /// then comes in part, its oldest rows back to disk; none fits, and nothing is read. Returns
    /// whether a page is on its way.
    @discardableResult
    public func loadOlder(slides: Bool = true, keepingFrom anchor: Date? = nil) -> Bool {
        guard spill != nil, olderOnDisk > 0, !isLoadingOlder, !isLoadingNewer else { return false }
        if !slides {
            guard items.count < Self.memoryCap else { return false }
        } else if filter != .all, filteredDepth >= Self.filteredReachLimit {
            return false
        } else if let anchor, pageRoom(droppable: { $0.createdAt > anchor }) <= 0 {
            return false
        }
        Task { @MainActor in await loadOlderPage(slides: slides, keepingFrom: anchor) }
        return true
    }

    /// Events the window may drop for a page: room under the cap, and the events past `anchor`.
    private func pageRoom(droppable: (FeedItem) -> Bool) -> Int {
        Self.slideCap - items.count + items.count(where: { !keepsOutsideWindow($0) && droppable($0) })
    }

    /// `loadOlder`, returning once the page is in the Feed (tests).
    func loadOlderPage(slides: Bool = true, keepingFrom anchor: Date? = nil) async {
        guard let spill, olderOnDisk > 0, !isLoadingOlder, !isLoadingNewer else { return }
        // A filter with few matches reaches its end at once: it reads at most as far back as shipped.
        // A window that does not slide (tests) stops at the cap.
        guard slides ? filter == .all || filteredDepth < Self.filteredReachLimit : items.count < Self.memoryCap else { return }
        let room = slides ? anchor.map { anchor in pageRoom { $0.createdAt > anchor } } ?? Int.max : Int.max
        guard room > 0 else { return }
        isLoadingOlder = true
        defer {
            isLoadingOlder = false
            if pressureWaiting { relieveMemoryPressure() }
            resumeReturnToNewest()
        }
        while olderOnDisk > 0 {
            let page = await spill.pop()
            // Another account's spill (sign-out, then sign-in) never takes this page.
            guard self.spill?.directory == spill.directory else { return }
            guard !page.isEmpty else {
                olderOnDisk = 0
                spilledIDs = []
                return
            }
            olderOnDisk = max(0, olderOnDisk - page.count)
            spilledIDs.subtract(page.map(\.id))
            // A scanned row on this page is in the window's run now, no longer apart from it.
            let scannedBefore = scanRows
            scanRows = max(0, scanRows - page.count)
            if !scannedIDs.isEmpty { scannedIDs.subtract(page.map(\.id)) }
            // A newer copy already in memory (the Mac re-reported it) wins; one the source
            // withdrew stays gone; what the person read while it was on disk comes back read.
            // A change the source made while it was on disk (a full reply read) comes back with it.
            let back = readBack(page, known: { itemIndex[$0] != nil })
            guard !back.isEmpty else { continue }
            // What does not fit above the reader's bound goes back to disk, the page's oldest.
            let (fit, rest) = splitPage(back, room: room, newest: true)
            if !rest.isEmpty {
                spill.push(rest)
                spilledIDs.formUnion(rest.map(\.id))
                olderOnDisk += rest.count
                // The scan's rows among them are back on top: it does not read them again.
                scanRows = max(0, scannedBefore - (page.count - rest.count))
            }
            readBackIDs.formUnion(fit.map(\.id))
            // At their time, a stable sort as `mergeHistory`'s: the window's own rows are newer
            // than any page on disk and do not move, and an older row the window kept (an open
            // ask, a reply on its way) goes below the page's newer events. Appended after it, the
            // page put that ask above newer events until the next re-sort moved it under the reader.
            var next = (items + fit).sorted { $0.createdAt > $1.createdAt }
            if slides {
                // The window slides: past the cap its newest events go to disk, far above the reader.
                windowLimit = Self.slideCap
                next = droppingNewest(next, to: Self.slideCap, keepingFrom: anchor)
            } else {
                // A window that does not slide stops at the cap: the page's oldest rows go back to disk.
                windowLimit = min(Self.memoryCap, max(windowLimit, next.count))
            }
            setItems(next)
            return
        }
    }

    /// A filter whose window cannot take the next older page (its matches are on screen, nothing above
    /// the reader may leave): its matches on that page come into memory below the window and the
    /// page stays on disk, as far back as `filteredReachLimit` and while the Feed holds at most
    /// `memoryCap` rows. Returns whether a page is on its way.
    @discardableResult
    public func scanOlder() -> Bool {
        guard spill != nil, filter != .all, olderOnDisk > scanRows, !isLoadingOlder, !isLoadingNewer,
              filteredDepth < Self.filteredReachLimit else { return false }
        Task { @MainActor in await scanOlderPage() }
        return true
    }

    /// `scanOlder`, returning once the page's matches are in the Feed (tests).
    func scanOlderPage() async {
        guard let spill, filter != .all, olderOnDisk > scanRows, !isLoadingOlder, !isLoadingNewer,
              filteredDepth < Self.filteredReachLimit else { return }
        isLoadingOlder = true
        defer {
            isLoadingOlder = false
            if pressureWaiting { relieveMemoryPressure() }
            resumeReturnToNewest()
        }
        let looking = filter, from = scanRows
        let page = await spill.peek(skipping: from, count: spill.pageSize)
        guard self.spill?.directory == spill.directory, filter == looking, scanRows == from else { return }
        guard !page.isEmpty else {
            scanRows = olderOnDisk
            return
        }
        let matches = readBack(page, leaves: true, known: { itemIndex[$0] != nil }).filter { looking.matches($0) && !$0.isDone }
        // At the cap the scan stops: the page is not taken.
        guard matches.count <= Self.memoryCap - rowsHeld() else { return }
        scanRows += page.count
        guard !matches.isEmpty else { return }
        scannedIDs.formUnion(matches.map(\.id))
        // Known, not new: the "N new" pill never counts them.
        readBackIDs.formUnion(matches.map(\.id))
        windowLimit = min(Self.memoryCap, max(windowLimit, items.count + matches.count))
        setItems((items + matches).sorted { $0.createdAt > $1.createdAt })
    }

    /// The scanned rows leave memory (the filter changed, the Feed returns to its newest): they are on
    /// disk already; what the person did to them goes with them.
    private func dropScanned() {
        scanRows = 0
        guard !scannedIDs.isEmpty else { return }
        let ids = scannedIDs
        scannedIDs = []
        var done: [String] = []
        for item in items where ids.contains(item.id) && scanTouched.contains(item.id) {
            if item.isDone { done.append(item.id) } else { noteAwayUpdate(item) }
        }
        scanTouched = []
        recordEvictedDone(done)
        let leaving = ids.filter { spilledIDs.contains($0) }
        guard items.contains(where: { leaving.contains($0.id) && !keepsOutsideWindow($0) }) else { return }
        items.removeAll { leaving.contains($0.id) && !keepsOutsideWindow($0) }
    }

    /// The person nears the top of the window while newer events wait on disk (they read deep in
    /// history, `loadOlder` past `memoryCap`): the nearest page of them comes back, read off the main
    /// thread, and the window's oldest go back to disk. Rows land above the reader, as a live event
    /// does (the list keeps the reader's row); the arrivals among them count as new there.
    ///
    /// `keepingThrough`: the time of a row a little below the reader's last row (the list's): the
    /// window's oldest go to disk only past it; a page that does not fit comes in part.
    public func loadNewer(keepingThrough anchor: Date? = nil) {
        guard spill != nil, newerOnDisk > 0, !isLoadingOlder, !isLoadingNewer else { return }
        Task { @MainActor in await loadNewerPage(keepingThrough: anchor) }
    }

    /// The next newer page: the newer spill's top first, then the arrivals in the order they came;
    /// each with the strays its time range holds. `arrived`: the page's arrivals (new to the person).
    private func popNewer() async -> (rows: [FeedItem], arrived: Set<String>)? {
        guard let newerSpill else { return nil }
        let generation = newerGeneration
        if newerSpillCount > 0 {
            let page = await newerSpill.pop()
            guard self.newerSpill?.directory == newerSpill.directory, newerGeneration == generation else { return nil }
            guard !page.isEmpty else {
                // The spill's cap dropped pages, or the system purged Caches: nothing more there.
                newerOnDisk = max(0, newerOnDisk - newerSpillCount)
                newerSpillCount = 0
                newerSpilledIDs = []
                newerFloor = nil
                newerCeiling = nil
                return ([], [])
            }
            newerSpillCount = max(0, newerSpillCount - page.count)
            newerOnDisk = max(0, newerOnDisk - page.count)
            newerSpilledIDs.subtract(page.map(\.id))
            let newest = page.map(\.createdAt).max()
            if newerSpillCount == 0 {
                newerFloor = nil
                newerCeiling = nil
            } else {
                // What is left on the stack is newer than this page: a row the window drops next must
                // be no newer than it.
                newerFloor = newest
            }
            let strays = takeStrays(upTo: newest)
            return (Self.joined(page, strays.rows), strays.new)
        }
        if let first = arrivalPages.first {
            arrivalPages.removeFirst()
            let page = await first.spill.pop()
            first.spill.discard()
            guard self.newerSpill?.directory == newerSpill.directory, newerGeneration == generation else { return nil }
            newerOnDisk = max(0, newerOnDisk - first.ids.count)
            // Every id the page held leaves, even when Caches was purged and it read back empty.
            arrivalIDs.subtract(first.ids)
            let lost = Set(first.ids).subtracting(page.map(\.id))
            if !lost.isEmpty { unseenNewIDs.removeAll { lost.contains($0) } }
            if arrivalPages.isEmpty, arrivals.isEmpty { lastArrivalAt = nil }
            let strays = takeStrays(upTo: first.newest)
            return (Self.joined(page, strays.rows), Set(page.map(\.id)).union(strays.new))
        }
        // The last of them: nothing else waits above the window (`newerOnDisk` may have been an estimate).
        let page = arrivals
        let strays = takeStrays(upTo: nil)
        arrivals = []
        newerOnDisk = 0
        arrivalIDs = []
        lastArrivalAt = nil
        return (Self.joined(page, strays.rows), Set(page.map(\.id)).union(strays.new))
    }

    /// A page and the strays that land with it, each event once: a stray is the newer copy of one
    /// whose older copy waited on disk (it came back into memory, then left again as a stray).
    private static func joined(_ page: [FeedItem], _ strays: [FeedItem]) -> [FeedItem] {
        guard !strays.isEmpty else { return page }
        let strayIDs = Set(strays.map(\.id))
        return page.filter { !strayIDs.contains($0.id) } + strays
    }

    /// A page as it comes back: not one already in memory (`known`) or withdrawn, with what the
    /// person read while it was away.
    /// `arrived`: live events that waited above the window; Mark All as Read marked the ones waiting
    /// then (`markAllRead`), so its time (the Mac's clock, not this phone's) does not judge them.
    /// `leaves`: the rows stay on disk (a scan): the source's newer copies stay noted for when they come back.
    private func readBack(_ page: [FeedItem], arrived: Set<String> = [], leaves: Bool = false, known: (String) -> Bool) -> [FeedItem] {
        var seen: Set<String> = []
        return page.filter { !known($0.id) && !removedWhileSpilled.contains($0.id) && seen.insert($0.id).inserted }.map { stored in
            var item = stored
            if let update = leaves ? awayUpdates[stored.id] : awayUpdates.removeValue(forKey: stored.id) {
                if !leaves { awayUpdateOrder.removeAll { $0 == stored.id } }
                // The source's newer copy, with what the person did to it kept (as `mergeHistory`).
                item = update
                item.isRead = stored.isRead || update.isRead
                item.isDone = stored.isDone
                item.resolution = stored.resolution ?? update.resolution
                item.replies = stored.replies
                item.pending = stored.pending ?? update.pending
                item.error = stored.error ?? update.error
                item.createdAt = stored.createdAt
                item.keepPlace(of: stored)
            }
            let throughMark = !arrived.contains(item.id) && allReadThrough.map({ item.createdAt <= $0 }) == true
            if readSet.contains(item.id) || throughMark { item.isRead = true }
            return item
        }
    }

    /// `loadNewer`, returning once the page is in the Feed (tests).
    func loadNewerPage(keepingThrough anchor: Date? = nil) async {
        guard spill != nil, newerOnDisk > 0, !isLoadingOlder, !isLoadingNewer else { return }
        let room = anchor.map { anchor in pageRoom { $0.createdAt < anchor } } ?? Int.max
        guard room > 0 else { return }
        isLoadingNewer = true
        defer {
            isLoadingNewer = false
            resumeReturnToNewest()
        }
        while newerOnDisk > 0 {
            guard let popped = await popNewer() else { return }
            let (page, arrived) = popped
            // The list counts arrivals as new once they show above the reader: not twice. One the page
            // drops (withdrawn, or already back) is not counted at all.
            let ids = Set(page.map(\.id))
            unseenNewIDs.removeAll { ids.contains($0) }
            let all = readBack(page, arrived: arrived, known: { itemIndex[$0] != nil })
            guard !all.isEmpty else { continue }
            // What does not fit below the reader's bound goes back above the window, the page's newest.
            let (back, rest) = splitPage(all, room: room, newest: false)
            putBackNewer(rest, arrived: arrived)
            // Rows the list showed before they went up, and strays (history): not new.
            readBackIDs.formUnion(back.map(\.id).filter { !arrived.contains($0) })
            // The window's oldest go back to disk below, far under a reader near the top.
            windowLimit = max(windowLimit, Self.slideCap)
            // These are the rows above the window themselves: none waits with the arrivals.
            setItems((back + items).sorted { $0.createdAt > $1.createdAt }, holdingNewer: false)
            return
        }
    }

    /// Back at the top with newer events on disk: the Feed shows its newest events again. The
    /// window and every newer page go onto the older spill in time order, keeping in memory the
    /// newer pages read back, up to `memoryLimit` (fewer, and the window's newest come back off the
    /// spill to fill it, as shipped held its newest `memoryLimit`); the Feed is written once more at the end, so the top never shows
    /// the pages passing through. The window keeps only its top rows meanwhile (the reader is at
    /// the top; the rest is far below), so `items` and the gathered pages stay within `memoryCap`.
    func returnToNewest() async {
        guard let spill, newerOnDisk > 0, !isLoadingOlder, !isLoadingNewer else { return }
        isLoadingNewer = true
        wantsNewest = false
        defer {
            isLoadingNewer = false
            returningIDs = []
            wantsNewest = false
        }
        dropScanned()
        let directory = spill.directory
        let generation = newerGeneration
        let pageSize = newerSpill?.pageSize ?? spill.pageSize
        // A window row released above what waits there (an ask answered since the last write) goes
        // with the rows above, at its time. Not the head a jump showed, nor what came in above it: they are
        // the top the reader sees until the newest replace them (sent above, the Feed showed no row at all
        // while the return ran: kit 20261204T133935Z, "none(rows=0)" at the top for 21 of 41 frames).
        let headTop = headShownIDs.isEmpty ? nil : items.first { headShownIDs.contains($0.id) }?.createdAt
        // The top a jump showed: its head and what came in above it while the jump ran (a live event), which are
        // the Feed's newest. Pushed below with the window, the newest event left the top as the return landed and
        // waited in the older spill under rows older than it (app probe 35123444: the pill's landing showed
        // stress-live-300, then stress-live-296 0.18 s later).
        func isJumpTop(_ item: FeedItem) -> Bool {
            headShownIDs.contains(item.id) || headTop.map { item.createdAt >= $0 } == true
        }
        if let floor = aboveWindowFloor {
            let released = items.filter { item in
                !keepsOutsideWindow(item) && !item.isDone && item.createdAt > floor && !isJumpTop(item)
            }
            if !released.isEmpty {
                for item in released { addStray(item) }
                let ids = Set(released.map(\.id))
                items.removeAll { ids.contains($0.id) }
            }
        }
        // The window (but what it keeps in memory anyway, and the head a jump showed) is newer than
        // all of the older spill.
        let leaving = items.filter { !keepsOutsideWindow($0) && !isJumpTop($0) }
        let window = leaving.filter { !$0.isDone }
        let windowIDs = window.map(\.id)
        // Done rows leave as the window drops them: their done flag stays for a re-report.
        recordEvictedDone(leaving.filter(\.isDone).map(\.id))
        spilledIDs.formUnion(windowIDs)
        spill.push(window)
        olderOnDisk += window.count
        // On disk now: only the rows a reader at the top can see stay shown until the newest replace
        // them: the head a jump showed, or else the window's top.
        let keep = headShownIDs.isEmpty ? max(0, Self.slideCap - Self.memoryLimit - pageSize) : 0
        let shown = Set(window.prefix(keep).map(\.id))
        let showing = items.filter { shown.contains($0.id) || isJumpTop($0) || keepsOutsideWindow($0) }
        if showing != items { items = showing }
        returnPeakRows = items.count
        var top: [FeedItem] = []
        var arrivedIDs: Set<String> = []
        while newerOnDisk > 0 {
            guard let popped = await popNewer(), self.spill?.directory == directory, newerGeneration == generation else { return }
            let (page, arrived) = popped
            arrivedIDs.formUnion(arrived)
            let topIDs = Set(top.map(\.id))
            let back = readBack(page, arrived: arrived,
                                known: { topIDs.contains($0) || (self.itemIndex[$0] != nil && !self.spilledIDs.contains($0)) })
            top = (back + top).sorted { $0.createdAt > $1.createdAt }
            returningIDs.formUnion(back.map(\.id))
            returnPeakRows = max(returnPeakRows, items.count + top.count)
            guard top.count > Self.memoryLimit else { continue }
            // Older than the rest of `top`, newer than everything pushed before: the spill's order holds.
            let overflow = Array(top[Self.memoryLimit...])
            top.removeLast(overflow.count)
            spilledIDs.formUnion(overflow.map(\.id))
            returningIDs.subtract(overflow.map(\.id))
            spill.push(overflow)
            olderOnDisk += overflow.count
        }
        // A window row the person marked done while this ran stays done when it comes back.
        recordEvictedDone(windowIDs.filter { item(id: $0)?.isDone == true })
        // What the person or the Mac did to the gathered rows while they were held here (a read, Mark
        // All as Read, a withdrawal) applies now.
        top = readBack(top, arrived: arrivedIDs, known: { _ in false })
        readBackIDs.formUnion(top.map(\.id).filter { !arrivedIDs.contains($0) })
        let gathered = Set(top.map(\.id)).union(arrivedIDs)
        unseenNewIDs.removeAll { gathered.contains($0) }
        // The window's rows are on disk now; what it keeps in memory stays, with any change made meanwhile.
        let pushed = Set(leaving.map(\.id))
        let stays = items.filter { !pushed.contains($0.id) }
        // A gathered row that came into memory meanwhile (an open ask re-reported) is there once.
        let stayIDs = Set(stays.map(\.id))
        top.removeAll { stayIDs.contains($0.id) }
        // The shipped window at the top holds the newest `memoryLimit` events. A jump's head and the pages
        // gathered above the window can be fewer (the window's own rows went to disk above): the window's newest
        // come back from the top of the older spill, where they are the newest it holds.
        var short = Self.memoryLimit - top.count - stays.count
        while short > 0, olderOnDisk > 0 {
            let page = await spill.pop()
            guard self.spill?.directory == directory, newerGeneration == generation else { return }
            guard !page.isEmpty else {
                olderOnDisk = 0
                spilledIDs = []
                break
            }
            olderOnDisk = max(0, olderOnDisk - page.count)
            spilledIDs.subtract(page.map(\.id))
            let have = Set(top.map(\.id)).union(stayIDs)
            let back = readBack(page, known: { have.contains($0) || (self.itemIndex[$0] != nil && !self.spilledIDs.contains($0)) })
            let (fit, rest) = splitPage(back, room: short, newest: true)
            if !rest.isEmpty {
                spill.push(rest)
                spilledIDs.formUnion(rest.map(\.id))
                olderOnDisk += rest.count
            }
            // Rows the list showed before they went down: not new.
            readBackIDs.formUnion(fit.map(\.id))
            top += fit
            short -= fit.count
        }
        windowLimit = Self.memoryLimit
        // These are the Feed's newest: nothing above them waits (and they are no longer held aside).
        returningIDs = []
        if newerOnDisk == 0 {
            head = []
            headShownIDs = []
        }
        setItems((top + stays).sorted { $0.createdAt > $1.createdAt }, holdingNewer: newerOnDisk > 0)
    }

    /// Starts the return to the newest the person asked for (`restoreWindow`) once no page load runs:
    /// a load still on its way when the top was reached (the pill's jump passes the first rows) runs
    /// it as it ends, or the list would stay at the window's top with the newest still on disk.
    private func resumeReturnToNewest() {
        guard wantsNewest else { return }
        guard newerOnDisk > 0 else {
            wantsNewest = false
            return
        }
        guard !returningToNewest, !isLoadingOlder, !isLoadingNewer else { return }
        returningToNewest = true
        Task { @MainActor in
            await returnToNewest()
            returningToNewest = false
        }
    }

    /// The list left its top before a return to the newest it asked for could start: it does not.
    /// Once a jump put the head in the window the return always runs (the head and the window are
    /// not one run of events until it is in).
    public func cancelReturnToNewest() {
        guard headShownIDs.isEmpty else { return }
        wantsNewest = false
    }

    /// The person is back at the top: the rows brought back for scrolling go back to disk, and
    /// with newer events on disk the Feed returns to its newest (`returnToNewest`).
    public func restoreWindow() {
        if newerOnDisk > 0 {
            wantsNewest = true
            resumeReturnToNewest()
            return
        }
        // A filtered Feed is short: its top and its end are the same rows, and the window grows
        // while a filter looks for older matches. It goes back once the whole Feed shows.
        guard windowLimit != Self.memoryLimit, filter == .all else { return }
        windowLimit = Self.memoryLimit
        setItems(items)
    }

    /// A memory warning: the Feed keeps its newest `pressureLimit` events (and every open ask);
    /// the rest go to the spill when there is one, or are dropped as the window drops them.
    public func relieveMemoryPressure() {
        // An older page on its way lands below the window: the window's rows pushed to disk now would
        // go above it there. The warning is handled as the page lands (a page read later).
        guard !isLoadingOlder else {
            pressureWaiting = true
            return
        }
        pressureWaiting = false
        windowLimit = Self.memoryLimit
        guard items.count > Self.pressureLimit else { return }
        let next = windowed(items, limit: Self.pressureLimit)
        if next != items { items = next }
    }

    /// The filtered list and the count, kept with the items instead of
    /// recomputed by every body that reads them.
    private func refreshDerived() {
        // In time order, newest first, as `items` is, for every filter: an open ask sits at its
        // own time like any event, and one that closes keeps its place in that order (Aziz,
        // 2026-11-29: no pinned Needs you group; the Needs you chip and the tab's badge find the
        // open ones).
        let visible = items.filter {
            !$0.isDone && filter.matches($0) && !mutedWorkspaces.contains($0.workspaceID) && !isOnClosedTab($0)
        }
        if visible != visibleItems { visibleItems = visible }
        let open = Set(items.lazy.filter { $0.needsYou && !$0.isDone && !self.isOnClosedTab($0) }.map(\.id))
        if open != needsYouIDs { needsYouIDs = open }
        if open.count != needsYouCount { needsYouCount = open.count }
        let unread = items.contains { !$0.isRead }
        if unread != hasUnread { hasUnread = unread }
    }

    /// Whether the Feed knows the ask with acpmux permission `permissionID` from `mac` closed:
    /// answered here, on the Mac or on another device, or marked done. Nil `mac` (a push from an
    /// older Worker) matches the ask on any Mac. False for an ask the Feed has not read yet (a
    /// reconnect that has not reloaded it); an Allow still on its way has no resolution
    /// yet, so it stays open.
    public func isClosedAsk(permissionID: String, mac: String?) -> Bool {
        guard let item = item(id: "ask-\(permissionID)") else { return false }
        if let mac, let owner = item.macID, mac != owner { return false }
        return item.isDone || !item.needsYou
    }

    /// The Macs whose own Feed requests (`MacNeedsYouFeed`) were read on their live link.
    @ObservationIgnored public var macRequestsRead: Set<String> = []

    /// Whether the Feed knows the Mac app's Feed request of push `eventID` (`feed-<id>`, from
    /// cmux-mobile-host `needs_you.rs`) on `mac` closed: that Mac's live list no longer has it,
    /// or it was marked done. False until that Mac's list was read on its live link.
    public func isClosedMacRequest(eventID: String, mac: String?) -> Bool {
        guard eventID.hasPrefix("feed-"), let mac, macRequestsRead.contains(mac) else { return false }
        guard let item = item(id: "macreq-\(mac)-\(eventID.dropFirst(5))") else { return true }
        return item.isDone || !item.needsYou
    }

    /// Persisted read flags (`FeedReadMarks`); nil keeps them in memory only (tests).
    @ObservationIgnored private var readMarks: FeedReadMarks?
    @ObservationIgnored private var readIDs: [String] = [] {
        didSet { readSet = Set(readIDs) }
    }
    /// `readIDs` as a set: every items write checks each item against it.
    @ObservationIgnored private var readSet: Set<String> = []
    /// Where each item is in `items`, by id: lookups from the live ledger (one per entry,
    /// per tree update) were linear scans.
    private var itemIndex: [String: Int] {
        if itemIndexStale { reindex() }
        return itemIndexStorage
    }
    @ObservationIgnored private var itemIndexStorage: [String: Int] = [:]
    /// Items were written inside a `batch`: the index is rebuilt at its next read.
    @ObservationIgnored private var itemIndexStale = false

    private func reindex() {
        var index: [String: Int] = [:]
        index.reserveCapacity(items.count)
        for (offset, item) in items.enumerated() where index[item.id] == nil { index[item.id] = offset }
        itemIndexStorage = index
        itemIndexStale = false
    }

    private func recordReadMarks() {
        let read = items.filter(\.isRead).map(\.id)
        let unread = Set(items.filter { !$0.isRead }.map(\.id))
        var next = readIDs.filter { !unread.contains($0) }
        let known = Set(next)
        next += read.filter { !known.contains($0) }
        guard next != readIDs else { return }
        readIDs = next
        readMarks?.save(next)
    }
    /// The list's offset is at its top (`FeedListController.syncAtTop`): a filter chosen there shows
    /// from the Feed's newest.
    @ObservationIgnored public var listAtOffsetTop = true
    /// Called after every change (live mode saves the Feed with `FeedArchive`).
    @ObservationIgnored public var onItemsChange: (@MainActor ([FeedItem]) -> Void)?
    public var filter: FeedFilter = .all {
        didSet {
            guard filter != oldValue else { return }
            // The last filter's scanned matches go (they are on disk); the new one reads its own.
            dropScanned()
            refreshDerived()
            // A filter chosen at the list's top shows from the Feed's newest, as the shipped one did with
            // every event in memory: deep in history, the head goes in above the window now and the return
            // to the newest runs. Off the top the reader keeps their row (as shipped) and newer pages come
            // as they scroll up.
            if newerOnDisk > 0, listAtOffsetTop {
                showHead()
                restoreWindow()
            }
        }
    }
    /// Whether the Mac's events have been read on the current link. Until
    /// then an empty Feed is unknown, not empty (live mode starts at
    /// `.connecting`; mock mode is always `.live`).
    public var syncState: SyncState = .live
    public enum SyncState: Hashable, Sendable { case connecting, live }
    public var mutedWorkspaces: Set<String> = [] {
        didSet { if mutedWorkspaces != oldValue { refreshDerived() } }
    }
    /// Each Mac's open tabs, by Mac id (``FeedOpenTabs``): a row whose tab closed is not listed.
    /// A Mac not here (not heard from yet) hides nothing. The rows stay in the store and the
    /// archive, so a tab a reconnect's partial tree left out comes back with the next tree.
    @ObservationIgnored private var openTabs: [String: FeedOpenTabs] = [:]

    /// `macID`'s open tabs changed (its tree arrived, or the launch snapshot was read).
    public func setOpenTabs(_ tabs: FeedOpenTabs, macID: String) {
        guard !macID.isEmpty, openTabs[macID] != tabs else { return }
        openTabs[macID] = tabs
        refreshDerived()
    }

    /// Writes `changed` workspaces' open tabs over the ones held for `macID`: the cost of the
    /// changed workspaces, not of the Mac's whole tree. False (and nothing done) when no tabs are
    /// held for the Mac, or when they are not its whole tree's: `setOpenTabs` sets those.
    @discardableResult
    public func updateOpenTabs(_ changed: [String: Set<String>], macID: String) -> Bool {
        guard !macID.isEmpty, let held = openTabs[macID], held.complete else { return false }
        let differing = changed.filter { held.tabsByWorkspace[$0.key] != $0.value }
        guard !differing.isEmpty else { return true }
        var tabs = held
        for (workspace, ids) in differing { tabs.tabsByWorkspace[workspace] = ids }
        openTabs[macID] = tabs
        refreshDerived()
        return true
    }

    /// `macID` was removed from the account: its rows are no longer checked against its tabs.
    public func forgetOpenTabs(macID: String) {
        guard openTabs.removeValue(forKey: macID) != nil else { return }
        refreshDerived()
    }

    /// Whether `item` is hidden because its tab was closed (see ``FeedItem/outlivesItsTab``).
    public func isOnClosedTab(_ item: FeedItem) -> Bool {
        guard !openTabs.isEmpty, let mac = item.macID, let tabs = openTabs[mac] else { return false }
        return !item.outlivesItsTab && tabs.closes(item)
    }
    /// Events that arrived while the person was scrolled away from the top.
    public private(set) var unseenNewIDs: [String] = []
    private var liveIndex = 0

    public init(items: [FeedItem], answersLocally: Bool = false, readMarks: FeedReadMarks? = nil,
                memoryPressure: MemoryPressure = .shared) {
        self.readMarks = readMarks
        let readIDs = readMarks?.load() ?? []
        self.readIDs = readIDs
        readSet = Set(readIDs)
        let read = readSet
        self.items = items.sorted { $0.createdAt > $1.createdAt }.map { item in
            var item = item
            if read.contains(item.id) { item.isRead = true }
            return item
        }
        self.answersLocally = answersLocally
        reindex()
        refreshDerived()
        memoryPressure.register(self) { [weak self] in self?.relieveMemoryPressure() }
    }

    /// Pull to refresh: re-reads the Mac's sessions and open asks through
    /// `actions`. Fails visibly (`refreshError`) with no Mac connected.
    public func refresh() async {
        guard let actions else {
            refreshError = answersLocally ? nil : Self.notConnectedRefreshMessage
            return
        }
        do {
            try await actions.refresh()
            refreshError = nil
        } catch is CancellationError {
        } catch {
            refreshError = actions.message(for: error)
        }
    }

    /// Recovery finishes opening the Macs' feeds before reading them again.
    public func retry(reconnect: @MainActor () async -> Void = {}) async {
        await reconnect()
        guard !Task.isCancelled else { return }
        await refresh()
    }

    #if DEBUG
    public func setRefreshErrorForDemo() {
        refreshError = Self.notConnectedRefreshMessage
    }

    /// FeedShiftProbe: the header's error goes again.
    public func clearRefreshErrorForDemo() {
        refreshError = nil
    }
    #endif

    public func clearRefreshError() { refreshError = nil }

    /// No Mac to send to: the item keeps its question and says why.
    private func failUnsent(_ id: String) {
        mutate(id) { $0.error = Self.notConnectedMessage }
    }

    /// What the Feed lists: not done, matching the filter, not muted (newest first).
    public private(set) var visibleItems: [FeedItem] = []

    public private(set) var needsYouCount = 0
    /// Some event is unread (Mark All Notifications as Read is enabled): kept with the derived
    /// lists, so the menu reads a flag that changes rarely instead of scanning every event.
    public private(set) var hasUnread = false
    /// The ids of the asks still waiting on the person (`needsYou`, not done). It changes only
    /// when an ask opens or closes: the notification sync keys on it, so a re-render or a re-read
    /// of the same asks does nothing.
    public private(set) var needsYouIDs: Set<String> = []

    public func count(_ filter: FeedFilter) -> Int { items.count(where: { filter.matches($0) && !isOnClosedTab($0) }) }

    public func insert(_ item: FeedItem, atTop: Bool) {
        // One already waiting above the window (on disk, or an arrival) is not new again.
        if !atTop, !newerSpilledIDs.contains(item.id), !arrivalIDs.contains(item.id), !strayIDs.contains(item.id),
           !returningIDs.contains(item.id) { unseenNewIDs.append(item.id) }
        writingLive = true
        defer { writingLive = false }
        var next = items
        // At its place in time: above every event that is not newer. A live event is the newest
        // and goes first; an older one (a Mac's request read on connect) goes where its time is.
        next.insert(item, at: next.firstIndex { $0.createdAt <= item.createdAt } ?? next.endIndex)
        setItems(next)
        // One the window did not take and that does not wait above it is not new to anyone.
        if !atTop, itemIndex[item.id] == nil, !arrivalIDs.contains(item.id), !strayIDs.contains(item.id) {
            unseenNewIDs.removeAll { $0 == item.id }
        }
    }

    public func clearUnseen() {
        // The top of the window is not the Feed's top while arrivals wait above it: they stay unseen.
        let unseen = unseenNewIDs.filter { arrivalIDs.contains($0) || newStrayIDs.contains($0) }
        if unseen != unseenNewIDs { unseenNewIDs = unseen }
    }

    public func markRead(_ id: String) { mutate(id) { $0.isRead = true } }

    /// Marks several events read in one write (the Mac's reads arrive together).
    public func markRead(_ ids: some Sequence<String>) {
        var next = items
        var changed = false
        for id in ids {
            if itemIndex[id] == nil,
               spilledIDs.contains(id) || newerSpilledIDs.contains(id) || arrivalIDs.contains(id) || strayIDs.contains(id)
               || returningIDs.contains(id),
               !readSet.contains(id) {
                // On disk: it comes back read (`loadOlderPage`), and stays read on a relaunch.
                readIDs.append(id)
                readMarks?.save(readIDs)
            }
            guard let index = itemIndex[id], !next[index].isRead else { continue }
            next[index].isRead = true
            changed = true
        }
        if changed { items = next }
    }

    /// Mark All Notifications as Read: every event in the Feed, in one write.
    public func markAllRead() {
        if olderOnDisk > 0 || newerOnDisk > 0 { allReadThrough = Date() }
        // Live events waiting above the window are read now, by id (their times are the Mac's).
        if !arrivalIDs.isEmpty || !newStrayIDs.isEmpty || !returningIDs.isEmpty {
            for index in arrivals.indices { arrivals[index].isRead = true }
            for index in strays.indices { strays[index].isRead = true }
            let waiting = arrivalIDs.union(newStrayIDs).union(returningIDs).subtracting(readSet)
            if !waiting.isEmpty {
                readIDs.append(contentsOf: waiting.sorted())
                readMarks?.save(readIDs)
            }
        }
        guard items.contains(where: { !$0.isRead }) else { return }
        items = items.map { item in
            var item = item
            item.isRead = true
            return item
        }
    }

    public func markUnread(_ id: String) {
        readIDs.removeAll { $0 == id }
        readMarks?.save(readIDs)
        mutate(id) { $0.isRead = false }
    }

    /// Marks an event done (swipe): it leaves the Feed; `undoDone` brings it back.
    public func markDone(_ id: String) {
        mutate(id) {
            $0.isDone = true
            $0.isRead = true
        }
        lastDoneID = id
    }

    public private(set) var lastDoneID: String?

    public func clearDone() { lastDoneID = nil }

    public func undoDone() {
        guard let id = lastDoneID else { return }
        if evictedDoneSet.contains(id) { evictedDoneIDs.removeAll { $0 == id } }
        mutate(id) { $0.isDone = false }
        lastDoneID = nil
    }

    /// Replaces every item (live mode starts empty).
    /// The signed-in account's read flags (`FeedReadMarks.forAccount`): another
    /// account on this phone never sees them, and the same account keeps them
    /// across sign-out (verify/persistence.md).
    public func useReadMarks(_ marks: FeedReadMarks?) {
        readMarks = marks
        readIDs = marks?.load() ?? []
    }

    /// Sign-out: the Feed's items leave memory (the account's archive is
    /// deleted by the caller); nothing is saved for it any more.
    public func clearForSignOut() {
        onItemsChange = nil
        onHeadChange = nil
        actions = nil
        // Signed out: the emptied Feed shows at once, and no frame's pass is left for it.
        derivedScheduler = nil
        derivedScheduled = false
        replaceAll([])
        useSpill(nil)
        evictedDoneIDs = []
        useReadMarks(nil)
    }

    public func replaceAll(_ next: [FeedItem]) {
        // A new list of every event: nothing waits above it.
        if newerOnDisk > 0 || !returningIDs.isEmpty {
            discardNewer()
            windowLimit = Self.memoryLimit
        }
        setItems(next.sorted { $0.createdAt > $1.createdAt }, holdingNewer: false)
        clearUnseen()
    }

    /// Inserts or replaces an item by id (live events are idempotent).
    public func upsert(_ item: FeedItem, atTop: Bool) {
        if let index = itemIndex[item.id] {
            var next = item
            next.isRead = items[index].isRead
            next.isDone = items[index].isDone
            next.resolution = items[index].resolution ?? item.resolution
            next.replies = items[index].replies
            next.keepPlace(of: items[index])
            if items[index] != next { items[index] = next }
        } else {
            insert(item, atTop: atTop)
        }
    }

    /// Adds history (events from before this launch or this connection) in
    /// time order. Known items keep what the person did with them (read, done,
    /// answered); nothing counts as newly arrived.
    public func mergeHistory(_ history: [FeedItem]) {
        var next = items
        var positions = itemIndex
        for item in history {
            if let index = positions[item.id] {
                var merged = item
                merged.isRead = next[index].isRead
                merged.isDone = next[index].isDone
                merged.resolution = next[index].resolution ?? item.resolution
                merged.replies = next[index].replies
                // A reply on its way, or why the last one failed, outlives a read of the ledger.
                merged.pending = next[index].pending ?? item.pending
                merged.error = next[index].error ?? item.error
                merged.createdAt = next[index].createdAt
                merged.keepPlace(of: next[index])
                next[index] = merged
            } else {
                positions[item.id] = next.count
                next.append(item)
            }
        }
        setItems(next.sorted { $0.createdAt > $1.createdAt })
    }

    public func item(id: String) -> FeedItem? { itemIndex[id].map { items[$0] } }

    /// Drops an item the source withdrew (a duplicate of another event).
    public func remove(_ id: String) {
        if arrivals.contains(where: { $0.id == id }) || strays.contains(where: { $0.id == id }) {
            // Waiting in memory: it just goes, nothing on disk has to be filtered.
            takeAway(id)
        } else if spilledIDs.contains(id) || newerSpilledIDs.contains(id) || arrivalIDs.contains(id) || returningIDs.contains(id) {
            removedWhileSpilled.insert(id)
        }
        if items.contains(where: { $0.id == id }) { items.removeAll { $0.id == id } }
        if unseenNewIDs.contains(id) { unseenNewIDs.removeAll { $0 == id } }
    }

    /// Marks an open ask resolved elsewhere (another device or the Mac).
    public func resolveElsewhere(_ id: String, text: String) {
        mutate(id) { item in
            guard item.resolution == nil else { return }
            if case .question(var question) = item.kind, question.isPending {
                question.state = .answered(AgentQuestionAnswer(selections: [:]))
                item.kind = .question(question)
            }
            item.resolution = text
        }
    }

    /// A watch closure is authoritative even while a local decline hides the controls.
    /// Clear a previous send error and keep this ask closed while its decision is read.
    package func closeBackgroundAsk(_ id: String) -> FeedItem? {
        guard let item = item(id: id), case .question(var question) = item.kind,
              question.hasBackgroundSkipID, item.needsYou || (question.state == .cancelled && item.attempt > 0) else { return nil }
        question.state = .answered(AgentQuestionAnswer(selections: [:]))
        mutate(id) {
            $0.kind = .question(question)
            $0.error = nil
            $0.resolution = "Resolved"
        }
        return self.item(id: id)
    }

    /// A read of the journal or a local decline finished. Only refine the same closed card.
    package func recordClosure(_ state: AgentQuestion.State, for expected: FeedItem) {
        mutate(expected.id) { item in
            guard item.macID == expected.macID, item.createdAt == expected.createdAt, item.attempt == expected.attempt,
                  case .question(var question) = item.kind, question.offersBackgroundSkip,
                  case .question(var original) = expected.kind, expected.resolution != nil,
                  state == .skipped || state == .cancelled else { return }
            // The watch can precede a successful local reply. It can refine a generic closure,
            // but a recorded decision already on the card wins.
            if original.state == .cancelled, state == .skipped, item.resolution == "Resolved" {
                original.state = .answered(AgentQuestionAnswer(selections: [:]))
            } else if item.resolution != expected.resolution { return }
            guard question == original else { return }
            question.state = state
            item.kind = .question(question)
            item.resolution = state == .skipped ? "Skipped" : "Cancelled"
        }
    }

    public func answer(_ id: String, answer: AgentQuestionAnswer) {
        if let actions, let item = item(id: id), case .question(let question) = item.kind {
            let attempt = item.attempt + 1
            mutate(id) { $0.error = nil; $0.attempt = attempt }
            applyAnswer(id, answer: answer)
            Task {
                do {
                    try await actions.answer(item, question: question, with: answer)
                } catch {
                    if actions.isAlreadyAnswered(error) { return settleAnsweredElsewhere(id, attempt: attempt) }
                    mutate(id) {
                        guard $0.attempt == attempt else { return }
                        $0.kind = .question(question)
                        $0.resolution = nil
                        $0.error = actions.message(for: error)
                    }
                }
            }
            return
        }
        guard answersLocally else { return failUnsent(id) }
        applyAnswer(id, answer: answer)
    }

    /// Declines a pending question (the agent continues without an answer).
    public func decline(_ id: String) {
        guard let item = item(id: id), case .question(let question) = item.kind, question.isPending else { return }
        guard actions != nil || answersLocally else { return failUnsent(id) }
        let attempt = item.attempt + 1
        mutate(id) {
            $0.error = nil
            $0.attempt = attempt
            var declined = question
            declined.state = .cancelled
            $0.kind = .question(declined)
            $0.resolution = "Declined"
            $0.isRead = true
        }
        let skip = question.hasBackgroundSkipID ? self.item(id: id) : nil
        guard let actions else {
            if let skip { recordClosure(.skipped, for: skip) }
            return
        }
        Task {
            do {
                try await actions.decline(item, question: question)
                if let skip { recordClosure(.skipped, for: skip) }
            } catch {
                // A zero-pending watch or a journal decision supersedes this optimistic decline.
                if let skip {
                    guard let current = self.item(id: id), current.kind == skip.kind, current.resolution == skip.resolution,
                          current.macID == skip.macID, current.createdAt == skip.createdAt else { return }
                }
                if actions.isAlreadyAnswered(error) { return settleAnsweredElsewhere(id, attempt: attempt) }
                mutate(id) {
                    guard $0.attempt == attempt else { return }
                    $0.kind = .question(question)
                    $0.resolution = nil
                    $0.error = actions.message(for: error)
                }
            }
        }
    }

    /// Copy for an ask that another device or the Mac answered first.
    public static let answeredElsewhere = "Already answered on your Mac"

    /// The Mac no longer waits on this ask: close the card, with no error.
    private func settleAnsweredElsewhere(_ id: String, attempt: Int) {
        mutate(id) { item in
            guard item.attempt == attempt else { return }
            item.pending = nil
            item.error = nil
            if case .question(var question) = item.kind, question.isPending {
                question.state = .answered(AgentQuestionAnswer(selections: [:]))
                item.kind = .question(question)
            }
            item.resolution = Self.answeredElsewhere
            item.isRead = true
        }
    }

    private func applyAnswer(_ id: String, answer: AgentQuestionAnswer) {
        mutate(id) { item in
            guard case .question(var question) = item.kind else { return }
            question.state = .answered(answer)
            item.kind = .question(question)
            item.resolution = question.summaryLines(answer).joined(separator: "\n")
            item.isRead = true
        }
    }

    /// Shown on a permission card while its Allow is signed and sent to the Mac.
    public static let sendingAllow = "Sending…"

    public func respond(_ id: String, option: ACPPermissionOption) {
        if let actions, let item = item(id: id), case .permission(let request) = item.kind {
            guard item.pending == nil else { return }
            let attempt = item.attempt + 1
            mutate(id) { $0.error = nil; $0.attempt = attempt }
            // An Allow is signed and says "Allowed" only once it went
            // out. A Deny is not signed and shows at once.
            if option.isAllow {
                mutate(id) { $0.pending = Self.sendingAllow }
            } else {
                applyRespond(id, option: option)
            }
            Task {
                do {
                    try await actions.respond(item, request: request, option: option)
                    guard option.isAllow else { return }
                    mutate(id) {
                        guard $0.attempt == attempt else { return }
                        $0.pending = nil
                        $0.resolution = Self.allowedText(option.name)
                        $0.isRead = true
                    }
                } catch {
                    if actions.isAlreadyAnswered(error) { return settleAnsweredElsewhere(id, attempt: attempt) }
                    mutate(id) {
                        guard $0.attempt == attempt else { return }
                        $0.pending = nil
                        $0.resolution = nil
                        $0.error = actions.message(for: error)
                    }
                }
            }
            return
        }
        guard answersLocally else { return failUnsent(id) }
        let delay = DeveloperOptions.mockApprovalDelay
        if option.isAllow, delay > .zero {
            guard item(id: id)?.pending == nil else { return }
            mutate(id) { $0.pending = Self.sendingAllow }
            Task {
                try? await Task.sleep(for: delay)
                mutate(id) { $0.pending = nil }
                applyRespond(id, option: option)
            }
            return
        }
        applyRespond(id, option: option)
    }

    /// The card's line after an Allow: the option's own words when they say more than
    /// "Allow" ("Allowed: Always for this chat"), else "Allowed" (full verify D12: "Allowed: Allow").
    static func allowedText(_ name: String) -> String {
        let plain = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch plain.lowercased() {
        case "", "allow", "yes", "approve", "ok": return "Allowed"
        case "allow once", "yes, once", "once": return "Allowed once"
        default: return "Allowed: \(plain)"
        }
    }

    private func applyRespond(_ id: String, option: ACPPermissionOption) {
        mutate(id) {
            $0.resolution = option.isAllow ? Self.allowedText(option.name) : "Denied"
            $0.isRead = true
        }
    }

    /// "Typing into the terminal…" while a terminal agent's reply is on its way.
    public static let typingIntoTerminal = "Typing into the terminal…"

    /// A reply to a terminal agent's event, typed into that terminal by
    /// `send` (nil: sent; else why not). Its state lives on the item, so a
    /// recycled cell neither loses the outcome nor sends it twice.
    public func replyToTerminal(_ id: String, text: String, send: @escaping (FeedItem, String) async -> String?) {
        guard let item = item(id: id), item.pending == nil else { return }
        mutate(id) {
            $0.pending = Self.typingIntoTerminal
            $0.error = nil
        }
        Task { @MainActor in
            let refusal = await send(item, text)
            mutate(id) {
                $0.pending = nil
                if let refusal {
                    $0.error = refusal
                } else {
                    $0.replies.append(text)
                    $0.isRead = true
                }
            }
        }
    }

    public func reply(_ id: String, text: String) {
        mutate(id) {
            $0.replies.append(text)
            $0.isRead = true
        }
    }

    private func mutate(_ id: String, _ body: (inout FeedItem) -> Void) {
        guard let index = itemIndex[id] else { return }
        var item = items[index]
        body(&item)
        if scannedIDs.contains(id), item != items[index] { scanTouched.insert(id) }
        // An unchanged item is not written (no re-render, no save).
        if item != items[index] { items[index] = item }
    }

    #if DEBUG
    /// The rig's change log: what each write changed (ids and fields), to find churn.
    static func logChange(from old: [FeedItem], to new: [FeedItem]) {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var fields: [String: Int] = [:]
        var added = 0
        for item in new {
            guard let prior = before[item.id] else { added += 1; continue }
            guard prior != item else { continue }
            let a = Mirror(reflecting: prior).children, b = Mirror(reflecting: item).children
            for (x, y) in zip(a, b) where String(describing: x.value) != String(describing: y.value) {
                fields[x.label ?? "?", default: 0] += 1
            }
        }
        let summary = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        feedChurnLog.notice("FEEDCHURN added=\(added, privacy: .public) removed=\(max(0, old.count + added - new.count), privacy: .public) changed=\(summary, privacy: .public)")
    }

    /// Adds the next scripted live event (mock arrivals; demo driver uses it).
    public func injectLiveEvent(atTop: Bool) {
        let samples = FeedStore.liveSamples(now: Date())
        let item = samples[liveIndex % samples.count]
        liveIndex += 1
        var copy = item
        copy.id = "\(item.id)-\(liveIndex)"
        insert(copy, atTop: atTop)
    }
    #endif
}
