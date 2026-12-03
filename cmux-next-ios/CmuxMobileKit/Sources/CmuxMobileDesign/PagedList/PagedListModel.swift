import Foundation
import Observation

/// Which way a ``PagedList`` grows (verify/paged-list.md).
public enum PagedListDirection: String, Sendable, Hashable, CaseIterable {
    /// Newest first, at the top, where the list opens; older pages join at the bottom
    /// as the reader scrolls down (the Feed, chat lists, the workspaces list).
    case down
    /// Newest last, at the bottom, where the list opens; older pages join at the top
    /// as the reader scrolls up (a chat's history). What the reader sees never moves
    /// when a page lands above it.
    case up
}

/// One page as a source answers it: items newest first, and where the next (older)
/// page starts, nil when this was the oldest.
public struct PagedListPage<Item: Sendable>: Sendable {
    public var items: [Item]
    public var nextCursor: String?

    public init(items: [Item], nextCursor: String?) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// The first page's state: what the whole list shows before it has rows.
public enum PagedListPhase: Equatable, Sendable {
    case loading
    case loaded
    case failed(String)
}

/// A paging edge's state: the older edge (the bottom of a `.down` list, the top of an `.up` one) or
/// the newer edge of a model that keeps only a window in memory.
public enum PagedListEdge: Equatable, Sendable {
    /// More rows exist; they are read as the reader nears the edge.
    case more
    case loading
    /// The last read failed; the edge offers Try Again.
    case failed(String)
    /// The last row is shown.
    case end
}

/// How many rows a ``PagedListModel`` keeps in memory (verify/paged-list.md, "Memory").
public struct PagedListMemory: Sendable, Equatable {
    /// Rows kept in memory and in the list around the reader; nil keeps every row.
    public var window: Int?

    /// Every row stays in memory (short lists).
    public static let unbounded = PagedListMemory(window: nil)

    /// About `rows` rows around the reader stay in memory and in the list; the rest wait in a file
    /// on disk (``PagedListSpillBudget``, 1 GB for every list together) and come back, in a few
    /// milliseconds, as the reader nears them. At least 120.
    public static func window(_ rows: Int) -> PagedListMemory { PagedListMemory(window: max(120, rows)) }

    /// Of a window of `window` rows in memory, the rows read ahead of the reader past the end of the
    /// rows shown, unshown, and the most the rows shown move at once: a quarter (50 of 200). A move
    /// takes them from memory, so the rows that leave and the rows that come land in one update, with
    /// no disk read on the way (I9-4). The list shows the rest (150 of 200); at most `window` row
    /// values are in memory.
    public static func readAhead(window: Int) -> Int { max(8, window / 4) }
}

/// A paged source's state for a ``PagedList``: rows in the order they show, the first page's phase
/// and both edges. One owner reads pages: one read in flight per edge, a refresh that drops the
/// answers it replaced, a second refresh that waits for the first, a source that repeats a cursor
/// or keeps answering empty pages stopped (verify/paged-list.md, "Paging guards").
///
/// The order lives in a linked list over ids (``PagedListOrder``), so a change costs O(1) wherever
/// it lands. With ``PagedListMemory/window(_:)`` only the rows around the reader are values in
/// memory; the rest are ids here and values on disk. Screens with their own model can drive
/// ``PagedList`` directly instead.
@MainActor
@Observable
public final class PagedListModel<Item: Identifiable & Equatable & Sendable> where Item.ID: Sendable {
    public typealias Loader = @MainActor (_ cursor: String?) async throws -> PagedListPage<Item>

    public let direction: PagedListDirection
    public private(set) var phase: PagedListPhase = .loading
    /// The older edge.
    public private(set) var edge: PagedListEdge = .more
    /// The newer edge: `.end` while the newest rows are in the list; `.more` or `.loading` while a
    /// windowed model holds them on disk because the reader is deep in the list.
    public private(set) var newerEdge: PagedListEdge = .end
    /// The rows in the list, newest first (the window, when memory is bounded).
    public private(set) var newestFirst: [Item] = []
    /// A first-page read runs over rows already shown (refresh).
    public private(set) var refreshing = false
    /// Why the last refresh failed while rows were showing (nil after one succeeds); the screen
    /// shows it, as the rows it keeps are older than the reader asked for.
    public private(set) var refreshFailure: String?
    /// Every row the model knows, in memory or on disk.
    public private(set) var total = 0
    /// Rows that arrived at the newest end while it was out of the window (a screen's "N new").
    public private(set) var unseenNewest = 0

    /// The rows in the order they show, top to bottom.
    public var items: [Item] { direction == .down ? newestFirst : newestFirst.reversed() }

    // MARK: State

    @ObservationIgnored private var order = PagedListOrder<Item.ID>()
    /// Row values in memory: every row when unbounded, else the window's (and changes not yet
    /// written to disk).
    @ObservationIgnored private var values: [Item.ID: Item] = [:]
    /// Values in memory the disk doesn't have yet.
    @ObservationIgnored private var dirty: Set<Item.ID> = []
    @ObservationIgnored private let windowSize: Int?
    /// The window's newest row (nil: the head).
    @ObservationIgnored private var windowStart: Item.ID?
    @ObservationIgnored private var windowIDs: [Item.ID] = []
    /// The row being read (the list reports it), which the window keeps near its middle.
    @ObservationIgnored private var reader: Item.ID?
    /// Rows of the window still on their way from disk (the window's edge on their side spins).
    @ObservationIgnored private var reads: Set<Item.ID> = []
    /// Rows with a disk read running: the window's (``reads``) and the ones read ahead (``staged``).
    @ObservationIgnored private var inFlight: Set<Item.ID> = []
    /// The rows just past the window's end the reader is heading to, read back from disk (or kept
    /// as they leave it) before the window gets there: a move takes them at once, so the rows that
    /// leave and the rows that come land in one update, with no disk read between (I9-4). Not
    /// shown; counted in ``valuesInMemory``.
    @ObservationIgnored private var staged: [Item.ID: Item] = [:]
    /// The ids ``staged`` should hold now, and in order from the window's end.
    @ObservationIgnored private var stageIDs: Set<Item.ID> = []
    @ObservationIgnored private var aheadIDs: [Item.ID] = []
    /// The reader last moved toward the older rows (true) or the newer ones: the side read ahead.
    @ObservationIgnored private var headingOlder = true
    /// Sizes rows before a move shows them (the list sets it, ``PagedList``): the rows read ahead,
    /// all landed, then a call back once their heights are known (true) or the list could not size
    /// them (false: the move goes ahead without). Nil: moves never wait.
    @ObservationIgnored var prepare: (@MainActor ([Item], @escaping @MainActor (Bool) -> Void) -> Void)? {
        didSet {
            // A new list (or none): its height cache is its own, so everything is asked of it again.
            preparing = []
            sizingRun = nil
            prepared.removeAll()
            unsizable.removeAll()
            prepareRun &+= 1
            prepareAhead()
        }
    }
    /// The list ``prepare`` belongs to: only it takes it back (two lists over one model).
    @ObservationIgnored weak var prepareOwner: AnyObject?
    /// Rows the list shows on screen at once (it reports them, ``PagedList``): the window keeps the
    /// screen in its middle, not only its top row. 0: unknown (the reported row alone).
    @ObservationIgnored var screenRows = 0
    /// The rows read ahead the list said it could not size: no move waits on them.
    @ObservationIgnored private var unsizable: Set<Item.ID> = []
    /// A move the list asked for at the window's end (``moveWindow(older:end:)``): rows toward the
    /// older end (negative: the newer), applied by the next rebuild.
    @ObservationIgnored private var forcedMove: Int?
    /// Rows the reader has gone back against ``headingOlder`` since it last went that way.
    @ObservationIgnored private var backtrack = 0
    /// The rows read ahead the list has sized (``prepare``), and the ones it is sizing.
    @ObservationIgnored private var prepared: Set<Item.ID> = []
    @ObservationIgnored private var preparing: Set<Item.ID> = []
    /// The sizing running (its ``prepareRun``), nil when none.
    @ObservationIgnored private var sizingRun: Int?
    @ObservationIgnored private var prepareRun = 0
    /// A move the reader is due waits for the list to size the rows it brings (``moveWaits(_:in:)``).
    @ObservationIgnored private var moveWaiting = false
    @ObservationIgnored private var rebuilding = false
    /// Moves whose rows read ahead were all sized when they applied, and moves that went ahead
    /// without that (the reader neared the window's end first, or turned) (the bench).
    @ObservationIgnored public private(set) var preparedMoves = 0
    @ObservationIgnored public private(set) var unpreparedMoves = 0
    /// Disk reads belong to this generation: a list read again from its first page drops older answers.
    @ObservationIgnored private var readGeneration = 0
    /// Rows that changed while their disk read ran: that read's value is older than the change, so
    /// it is dropped and the row read again.
    @ObservationIgnored private var staleReads: Set<Item.ID> = []
    @ObservationIgnored private let spill: Spill?

    @ObservationIgnored private var loader: Loader
    @ObservationIgnored private var changeStream: (() -> AsyncStream<[PagedListChange<Item>]>)?
    /// The older edge as the source has it (``edge`` adds the window's own).
    @ObservationIgnored private var sourceEdge: PagedListEdge = .more
    @ObservationIgnored private var cursor: String?
    /// Cursors read since the first page: a source that answers one again would loop.
    @ObservationIgnored private var usedCursors: Set<String> = []
    @ObservationIgnored private var emptyPages = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var firstRead: Task<Void, Never>?
    /// Changes received since the last flush; applied together once per run loop turn, so a flood
    /// of changes costs one list update (one frame), not one per change.
    @ObservationIgnored private var pending: [PagedListChange<Item>] = []
    @ObservationIgnored private var flushQueued = false
    /// Changes applied (the lab and the stress bench count them).
    @ObservationIgnored public private(set) var changesApplied = 0
    /// List updates the changes cost (one per flush).
    @ObservationIgnored public private(set) var flushes = 0
    /// Pages a source answered with a cursor it had already given, or a run of empty pages, that
    /// the model stopped at (tests).
    @ObservationIgnored public private(set) var stoppedLoops = 0
    /// Rows the disk could not give back (a failed read, a damaged record): dropped from the list
    /// once, never asked for again (tests).
    @ObservationIgnored public private(set) var lostRows = 0
    /// Times a windowed model's window moved (its newest row changed), and the main-thread time its
    /// own window work took, in all and at most once (ms): the bench's window-move measure (I9-4).
    @ObservationIgnored public private(set) var windowMoves = 0
    @ObservationIgnored public private(set) var windowWorkMs: Double = 0
    @ObservationIgnored public private(set) var windowWorkMaxMs: Double = 0
    /// The text a failure shows.
    // retry-prompt-ok: the line over the list's own Try Again (PagedList's failed edge), which reads the page again when the reader asks
    @ObservationIgnored public var message: (any Error) -> String = { _ in String(localized: "Check your connection and try again.") }

    /// At most this many empty pages in a row before the older edge ends.
    static var emptyPageLimit: Int { 8 }

    /// The disk side of a windowed model (type-erased: only `Codable` rows spill).
    private struct Spill {
        var write: ([Item]) -> Void
        var read: ([Item.ID], @escaping @MainActor @Sendable ([Item.ID: Item]) -> Void) -> Void
        var remove: ([Item.ID]) -> Void
        var removeAll: () -> Void
        var stats: (@escaping @MainActor @Sendable (Int, Int, Int) -> Void) -> Void
    }

    public init(direction: PagedListDirection, loader: @escaping Loader) {
        self.direction = direction
        self.loader = loader
        windowSize = nil
        spill = nil
    }

    private init(direction: PagedListDirection, window: Int?, spill: Spill?, loader: @escaping Loader) {
        self.direction = direction
        self.loader = loader
        windowSize = window
        self.spill = spill
    }

    /// Reads `source`'s pages and, once ``listen()`` runs, its changes. A source with its first page
    /// on hand (``PagedListSource/firstPageNow()``) starts the model loaded.
    public convenience init<Source: PagedListSource>(direction: PagedListDirection, source: Source) where Source.Item == Item {
        self.init(direction: direction) { [weak source] cursor in
            guard let source else { throw CancellationError() }
            return try await source.page(after: cursor)
        }
        changeStream = { [weak source] in source?.changes() ?? AsyncStream { $0.finish() } }
        start(with: source.firstPageNow())
    }

    /// The first page a source held when the model was made (``PagedListSource/firstPageNow()``):
    /// the model is loaded with it at once, as if ``loadFirst()`` had read it, so the list's first
    /// layout draws the rows (or the empty state), never the loading state. A later
    /// ``loadFirst()`` reads the page again as a refresh does, over the rows shown. A windowed
    /// model keeps only its window of the page in memory, as with any page.
    private func start(with page: PagedListPage<Item>?) {
        guard let page else { return }
        replaceAll(Self.unique(page.items))
        cursor = page.nextCursor
        sourceEdge = page.nextCursor == nil ? .end : .more
        phase = .loaded
        rebuild()
    }

    /// Applies the source's changes until the stream ends or the caller's task is cancelled (call
    /// it from the screen's `.task`).
    public func listen() async {
        guard let changeStream else { return }
        for await batch in changeStream() {
            receive(batch)
        }
    }

    /// The disk side's counts (the lab and the bench): rows on disk, rows the disk couldn't take
    /// (kept in memory), the file's size. Nothing for an unbounded model.
    public func spillStats(_ done: @escaping @MainActor @Sendable (_ onDisk: Int, _ inMemory: Int, _ fileBytes: Int) -> Void) {
        spill?.stats(done)
    }

    /// Row values in memory now, the ones shown and the ones read ahead of the reader (the bench's
    /// memory bound: at most the window, ``PagedListMemory/window(_:)``).
    public var valuesInMemory: Int { values.count + staged.count }

    /// The rows a window of `size` shows: the rest of it is read ahead (``PagedListMemory/readAhead(window:)``).
    private static func shown(_ size: Int) -> Int { size - PagedListMemory.readAhead(window: size) }

    // MARK: Reading pages

    /// Reads the first page (again: the rows shown stay until it lands). A refresh asked for while
    /// one runs waits for it instead of reading twice.
    public func loadFirst() async {
        if let firstRead {
            await firstRead.value
            return
        }
        let read = Task { await self.readFirst() }
        firstRead = read
        await read.value
        firstRead = nil
    }

    private func readFirst() async {
        generation &+= 1
        let run = generation
        if order.isEmpty { phase = .loading } else { refreshing = true }
        defer { if run == generation { refreshing = false } }
        do {
            let page = try await loader(nil)
            guard run == generation else { return }
            let fresh = Self.unique(page.items)
            if page.nextCursor != nil, let last = fresh.last, order.contains(last.id), order.after(last.id) != nil {
                // The older rows already read stay (and so does the reader in them); their cursor
                // still reads what comes after them.
                mergeHead(fresh, through: last.id)
                if sourceEdge == .loading { sourceEdge = cursor == nil ? .end : .more }
            } else {
                replaceAll(fresh)
                cursor = page.nextCursor
                usedCursors = []
                emptyPages = 0
                sourceEdge = page.nextCursor == nil ? .end : .more
            }
            phase = .loaded
            refreshFailure = nil
            rebuild()
        } catch {
            guard run == generation else { return }
            if order.isEmpty {
                phase = .failed(message(error))
            } else {
                // The rows stay. A page read this refresh superseded left the edge spinning: it
                // can read again.
                refreshFailure = message(error)
                if sourceEdge == .loading { sourceEdge = cursor == nil ? .end : .more }
                rebuild()
            }
        }
    }

    /// Reads the next (older) rows: from disk when the window's older end is not the list's, else
    /// the source's next page. Does nothing while a read runs, at the end, or before the first page.
    public func loadMore() async {
        if windowSize != nil, let last = windowIDs.last, last != order.tail {
            moveWindow(older: true, end: last)
            return
        }
        guard phase == .loaded, firstRead == nil, sourceEdge == .more || isFailed(sourceEdge), let cursor else { return }
        let run = generation
        sourceEdge = .loading
        usedCursors.insert(cursor)
        rebuild()
        do {
            let page = try await loader(cursor)
            guard run == generation else { return }
            let fresh = Self.unique(page.items).filter { !order.contains($0.id) }
            for item in fresh {
                order.append(item.id)
                store(item)
            }
            emptyPages = fresh.isEmpty ? emptyPages + 1 : 0
            if let next = page.nextCursor, usedCursors.contains(next) || emptyPages >= Self.emptyPageLimit {
                // A cursor it already gave (or page after empty page) would read forever.
                stoppedLoops += 1
                self.cursor = nil
                sourceEdge = .end
            } else {
                self.cursor = page.nextCursor
                sourceEdge = page.nextCursor == nil ? .end : .more
            }
            rebuild()
        } catch {
            guard run == generation else { return }
            sourceEdge = .failed(message(error))
            rebuild()
        }
    }

    /// Reads the newer rows a windowed model holds on disk (the reader neared the newer edge).
    public func loadNewer() {
        guard windowSize != nil, let first = windowIDs.first, first != order.head else { return }
        moveWindow(older: false, end: first)
    }

    /// The list neared the window's older or newer end (`end`): the rows past it are read ahead on
    /// that side. The window follows the row being read (``reading(_:)``), which it keeps in its
    /// middle, so it never passes the reader; with no reader in the window (the list hasn't
    /// reported one), `end` is taken as the reader and the window moves toward it, at most the rows
    /// read ahead (as for a reader that strays, ``reading(_:)``). Asking again,
    /// before or after the rows are back, moves nothing. One move at a time: none while the window
    /// waits on a disk read.
    private func moveWindow(older: Bool, end: Item.ID) {
        guard windowSize != nil, reads.isEmpty else { return }
        // A reader in the window moves it itself (``reading(_:)``), and its direction is its own: the
        // list asks for both ends on every scroll step while both are near (a short window, short
        // rows), which must not swap the rows read ahead back and forth.
        // Only a screen already at the window's end on the asked side moves it from here: one that
        // shows more rows than the window's middle leaves can't get its reported row to stray.
        if let reader, let at = windowIDs.firstIndex(of: reader), let size = windowSize {
            let screen = onScreen(at, count: windowIDs.count)
            let margin = Self.edgeMargin(size)
            let toEnd = older ? windowIDs.count - 1 - screen.upperBound : screen.lowerBound
            let toOther = older ? screen.lowerBound : windowIDs.count - 1 - screen.upperBound
            let end = older ? windowIDs.last : windowIDs.first
            let reach = PagedListMemory.readAhead(window: size)
            // Never so far that the other end comes near (the list asks for both on every step: it
            // would move back, for good), nor so far that a row on screen leaves the window.
            let most = min(abs(clampedShift(older ? reach : -reach, at, count: windowIDs.count)), toOther - margin - 1)
            guard toEnd <= margin, most > 0, end != (older ? order.tail : order.head) else { return }
            headingOlder = older
            backtrack = 0
            forcedMove = older ? most : -most
            rebuild()
            return
        }
        headingOlder = older
        backtrack = 0
        reader = end
        rebuild()
    }

    /// Try Again on whichever read failed.
    public func retry() async {
        if case .failed = phase { await loadFirst() } else if isFailed(sourceEdge) { await loadMore() }
    }

    /// The row being read (the list reports it as the reader scrolls): a windowed model keeps it in
    /// the middle of its window, moving the window a few rows at a time as the reader goes, and reads
    /// the rows past the window's end the reader heads to back from disk ahead of them.
    public func reading(_ id: Item.ID?) {
        guard windowSize != nil, id != reader else { return }
        let was = reader.flatMap { windowIDs.firstIndex(of: $0) }
        reader = id
        guard let id, let size = windowSize, let at = windowIDs.firstIndex(of: id) else { return }
        if let was, at != was {
            if (at > was) == headingOlder {
                backtrack = 0
            } else {
                // Back against the way it was heading: a turn once it has gone back a few rows (a
                // fling's last row or a finger easing back is not one, and keeps the rows read ahead).
                backtrack += abs(at - was)
                if backtrack >= Self.edgeMargin(size) {
                    headingOlder = at > was
                    backtrack = 0
                    restage()
                }
            }
        }
        if strays(at, in: windowIDs, size: Self.shown(size)) {
            if moveWaits(at, in: windowIDs) {
                moveWaiting = true
                prepareAhead()
            } else {
                rebuild()
            }
        }
    }

    /// The reader asked for the newest rows (a "N new" pill, a jump): the window goes to the head.
    public func showNewest() {
        unseenNewest = 0
        guard windowSize != nil else { return }
        reader = nil
        windowStart = nil
        headingOlder = true
        backtrack = 0
        rebuild()
    }

    // MARK: Live changes

    /// Changes from a live source; coalesced and applied once per run loop turn.
    public func receive(_ changes: [PagedListChange<Item>]) {
        pending += changes
        guard !flushQueued else { return }
        flushQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    private func flush() {
        flushQueued = false
        let changes = pending
        pending = []
        guard !changes.isEmpty else { return }
        apply(changes)
        changesApplied += changes.count
        flushes += 1
    }

    /// Items that arrived live at the newest end (a new message, a new chat).
    public func receiveNewest(_ items: [Item]) { apply([.newest(items)]) }

    /// An item's new value, in place.
    public func update(_ item: Item) { apply([.update([item])]) }

    public func remove(_ id: Item.ID) { apply([.remove([id])]) }

    private func apply(_ changes: [PagedListChange<Item>]) {
        var removed: [Item.ID] = []
        for change in changes {
            switch change {
            case .newest(let items):
                let away = windowSize != nil && windowIDs.first != nil && windowIDs.first != order.head
                for item in Self.unique(items).reversed() {
                    if away, !order.contains(item.id) { unseenNewest += 1 }
                    order.insertAtHead(item.id)
                    store(item)
                }
            case .insert(let items, let after):
                // An anchor the model hasn't read: the rows show when their page is read.
                guard order.contains(after) else { continue }
                var anchor = after
                for item in Self.unique(items) where item.id != anchor {
                    order.insert(item.id, after: anchor)
                    store(item)
                    anchor = item.id
                }
            case .update(let items):
                for item in items where order.contains(item.id) { store(item) }
            case .remove(let ids):
                for id in ids where order.contains(id) {
                    order.remove(id)
                    values[id] = nil
                    staged[id] = nil
                    dirty.remove(id)
                    removed.append(id)
                }
            case .move(let id, let after):
                guard order.contains(id) else { continue }
                if let after { order.insert(id, after: after) } else { order.insertAtHead(id) }
            }
        }
        spill?.remove(removed)
        if phase != .loaded, !order.isEmpty { phase = .loaded }
        rebuild()
    }

    // MARK: The window

    private func store(_ item: Item) {
        values[item.id] = item
        if spill != nil { dirty.insert(item.id) }
        if inFlight.contains(item.id) { staleReads.insert(item.id) }
        // A row read ahead with a new value: sized again before a move waits on it (a sizing running
        // has the old value: asked again).
        prepared.remove(item.id)
        unsizable.remove(item.id)
        if preparing.contains(item.id) { preparing.remove(item.id) }
    }

    private func replaceAll(_ fresh: [Item]) {
        order = PagedListOrder()
        values.removeAll(keepingCapacity: true)
        dirty.removeAll()
        reads.removeAll()
        inFlight.removeAll()
        staged.removeAll()
        stageIDs.removeAll()
        aheadIDs.removeAll()
        headingOlder = true
        backtrack = 0
        prepared.removeAll()
        preparing.removeAll()
        unsizable.removeAll()
        sizingRun = nil
        prepareRun &+= 1
        moveWaiting = false
        staleReads.removeAll()
        readGeneration += 1
        spill?.removeAll()
        windowStart = nil
        reader = nil
        unseenNewest = 0
        for item in fresh {
            order.append(item.id)
            store(item)
        }
    }

    /// `fresh`, a first page read again, takes the place of the rows from the head through `last`.
    private func mergeHead(_ fresh: [Item], through last: Item.ID) {
        let keep = Set(fresh.map(\.id))
        var gone: [Item.ID] = []
        var cursor = order.head
        while let id = cursor {
            cursor = order.after(id)
            if !keep.contains(id) { gone.append(id) }
            if id == last { break }
        }
        for id in gone {
            order.remove(id)
            values[id] = nil
            staged[id] = nil
            dirty.remove(id)
        }
        spill?.remove(gone)
        for item in fresh.reversed() {
            order.insertAtHead(item.id)
            if values[item.id] != item { store(item) }
        }
    }

    /// Recomputes the window around the reader, takes the rows read ahead that entered it, keeps the
    /// rows that left it just past its end (or sends them to disk), reads back what is still missing,
    /// and publishes the rows in memory and both edges. O(window) per call; nothing it publishes is
    /// set again unchanged, so a call that changes nothing the list shows costs the screen no update.
    private func rebuild() {
        if total != order.count { total = order.count }
        guard let size = windowSize else {
            newestFirst = order.all().compactMap { values[$0] }
            edge = sourceEdge
            newerEdge = .end
            return
        }
        let started = ContinuousClock.now
        // A move: the window shifted under a reader in it (not rows arriving at the head, not a jump).
        var moved = false
        let ready = !stageIDs.isEmpty && stageIDs.subtracting(prepared).count <= Self.edgeMargin(size) / 3
        moveWaiting = false
        rebuilding = true
        defer {
            rebuilding = false
            if moved {
                windowMoves += 1
                if prepare != nil { if ready { preparedMoves += 1 } else { unpreparedMoves += 1 } }
            }
            let spent = ContinuousClock.now - started
            let ms = Double(spent.components.seconds) * 1000 + Double(spent.components.attoseconds) / 1e15
            windowWorkMs += ms
            windowWorkMaxMs = max(windowWorkMaxMs, ms)
        }
        if let start = windowStart, !order.contains(start) { windowStart = nil }
        let span = Self.shown(size)
        var ids = order.ids(from: windowStart ?? order.head, count: span)
        let force = forcedMove
        forcedMove = nil
        if let reader, order.contains(reader) {
            let at = ids.firstIndex(of: reader)
            if let at, force != nil || strays(at, in: ids, size: span) {
                if force == nil, moveWaits(at, in: ids) {
                    moveWaiting = true
                } else {
                    // Toward the middle (or the end the list asked for) by at most the rows read ahead
                    // (a reader that went on while the move waited is a little past it), so the move
                    // takes only rows in memory; never past the reader.
                    let shift = force.map { clampedShift($0, at, count: ids.count) }
                        ?? clampedShift(middle(at, count: ids.count) - span / 2, at, count: ids.count)
                    if shift != 0 {
                        moved = true
                        let start = shift > 0 ? ids[shift] : order.walkBack(from: ids[0], steps: -shift)
                        windowStart = start == order.head ? nil : start
                        ids = order.ids(from: windowStart ?? order.head, count: span)
                    }
                }
            } else if at == nil {
                // The reader is outside the window (a jump): the window centers on it.
                let start = order.walkBack(from: reader, steps: span / 2)
                windowStart = start == order.head ? nil : start
                ids = order.ids(from: windowStart ?? order.head, count: span)
            }
        }
        windowIDs = ids
        let inWindow = Set(ids)

        // Into the window from the rows read ahead: already in memory, no disk read.
        // (A row changed since it was staged has its newer value in the window already.)
        if !staged.isEmpty {
            for id in ids {
                if let value = staged.removeValue(forKey: id), values[id] == nil { values[id] = value }
            }
        }
        // Out of the window: kept just past its end when the reader heads there, else to disk (only
        // what the disk doesn't have) and out of memory.
        var left: [Item.ID: Item] = [:]
        for (id, value) in values where !inWindow.contains(id) { left[id] = value }
        if !left.isEmpty { values = values.filter { inWindow.contains($0.key) } }
        restage(leaving: left)

        // Into the window from disk: what the reads ahead didn't have yet.
        let missing = ids.filter { values[$0] == nil }
        reads = Set(missing)
        let unasked = missing.filter { !inFlight.contains($0) }
        if !unasked.isEmpty { readBack(unasked) }

        // The rows shown: the run of rows in memory around the reader (a row still on its way from
        // disk ends it, and that side's edge spins).
        let center = reader.flatMap { ids.firstIndex(of: $0) } ?? 0
        var low = min(center, max(0, ids.count - 1))
        var high = low
        if ids.isEmpty || values[ids[low]] == nil {
            low = 0
            high = -1
            if let first = ids.firstIndex(where: { values[$0] != nil }) {
                low = first
                high = first
            }
        }
        var shown: [Item] = []
        if high >= low {
            while low > 0, values[ids[low - 1]] != nil { low -= 1 }
            while high + 1 < ids.count, values[ids[high + 1]] != nil { high += 1 }
            shown = ids[low...high].compactMap { values[$0] }
        }
        if shown != newestFirst { newestFirst = shown }
        let headShown = high >= low && low == 0 && ids.first == order.head
        let tailShown = high >= low && high == ids.count - 1 && ids.last == order.tail
        let newer: PagedListEdge = headShown || order.isEmpty ? .end : (reads.isEmpty ? .more : .loading)
        let older: PagedListEdge = tailShown || order.isEmpty ? sourceEdge : (reads.isEmpty ? .more : .loading)
        if newerEdge != newer { newerEdge = newer }
        if edge != older { edge = older }
        if headShown, unseenNewest != 0 { unseenNewest = 0 }
    }

    /// Whether the reader, at `at` in the rows shown `ids` (`size` of them), is further from their
    /// middle than the rows read ahead reach (``PagedListMemory/readAhead(window:)``, a third of the
    /// rows shown) or as far, so they move to put it back in the middle: a step of at most the rows read ahead,
    /// so a move never waits on the disk, and once per that many rows the reader goes, one update
    /// each. They never move past either end of the list.
    private func strays(_ at: Int, in ids: [Item.ID], size: Int) -> Bool {
        let reach = PagedListMemory.readAhead(window: windowSize ?? size)
        let mid = middle(at, count: ids.count)
        return (mid <= size / 2 - reach && ids.first != order.head) || (mid >= size / 2 + reach && ids.last != order.tail)
    }

    /// The rows on screen in a window of `count` rows whose reported row (the top one) is at `at`:
    /// toward the newer rows from it in an `.up` list, the older ones in a `.down` one.
    private func onScreen(_ at: Int, count: Int) -> ClosedRange<Int> {
        guard screenRows > 0 else { return at ... at }
        // With the row the reported one follows: the list reports the next row when the top one is
        // cut, and the cut row is still on screen.
        return direction == .down ? max(0, at - 1) ... min(count - 1, at + screenRows - 1)
            : max(0, at - screenRows + 1) ... min(count - 1, at + 1)
    }

    /// `shift` (rows toward the older end, or the newer one when negative) at most the rows read ahead
    /// and never so far that a row on screen, the reader's included, leaves the window.
    private func clampedShift(_ shift: Int, _ at: Int, count: Int) -> Int {
        let reach = PagedListMemory.readAhead(window: windowSize ?? count)
        let screen = onScreen(at, count: count)
        return shift > 0 ? min(shift, reach, screen.lowerBound) : -min(-shift, reach, count - 1 - screen.upperBound)
    }

    /// The middle of the screen (``onScreen(_:count:)``).
    private func middle(_ at: Int, count: Int) -> Int {
        let screen = onScreen(at, count: count)
        return (screen.lowerBound + screen.upperBound) / 2
    }

    /// Whether a move due with the reader at `at` in the rows shown `ids` waits for the list to size
    /// the rows it brings (``prepare``): they are read ahead (all landed) and sized a few per frame,
    /// and the move applies once they all are, so its update lays them out at known heights (I9-4).
    /// A reader within ``edgeMargin(_:)`` rows of the window's end on its side, or heading away from
    /// the rows read ahead, moves it at once, as with no list to size them.
    private func moveWaits(_ at: Int, in ids: [Item.ID]) -> Bool {
        guard prepare != nil, let size = windowSize, !stageIDs.isEmpty, stageIDs != unsizable else { return false }
        let older = middle(at, count: ids.count) >= ids.count / 2
        guard older == headingOlder else { return false }
        // From the screen's leading row: the one that reaches the window's end first.
        let screen = onScreen(at, count: ids.count)
        let toEnd = older ? ids.count - 1 - screen.upperBound : screen.lowerBound
        guard toEnd > Self.edgeMargin(size) else { return false }
        // A few rows unsized (a live list's rows ahead that changed while the rest were sized) are
        // measured in the move's update; more wait.
        return stageIDs.subtracting(prepared).count > Self.edgeMargin(size) / 3
    }

    /// Rows from the window's end at which a move that waits for its rows' sizes goes ahead without
    /// them (12 of a window of 200: about a screen).
    static func edgeMargin(_ size: Int) -> Int { PagedListMemory.readAhead(window: size) / 4 }

    /// Asks the list to size the rows read ahead (``prepare``) once they have all landed; a move
    /// waiting for them applies when it answers.
    private func prepareAhead() {
        guard let prepare, !stageIDs.isEmpty, !stageIDs.isSubset(of: prepared), stageIDs != unsizable,
              stageIDs.allSatisfy({ staged[$0] != nil }) else { return }
        // One sizing at a time. A live list changes the rows ahead often (a row that moves to the top
        // shifts them by one): the sizing running carries on, and what it sized still counts; the
        // rows it didn't have are asked for when it answers (the list skips rows it has sized). One
        // for rows mostly no longer ahead (a turn, a move that went ahead unsized) is replaced: the
        // next move's rows would otherwise wait behind it.
        if sizingRun != nil {
            let needed = stageIDs.subtracting(prepared)
            guard preparing.intersection(needed).count * 2 < needed.count else { return }
        }
        let ids = stageIDs
        preparing = ids
        prepareRun &+= 1
        let run = prepareRun
        sizingRun = run
        // Nearest the window first: the rows the reader reaches first.
        prepare(aheadIDs.compactMap { staged[$0] }) { [weak self] sized in
            guard let self, run == self.prepareRun else { return }
            self.sizingRun = nil
            // Rows edited while it ran left ``preparing``: their sizes are of the old values.
            let done = self.preparing.intersection(self.stageIDs)
            self.preparing = []
            if sized { self.prepared.formUnion(done) } else { self.unsizable = self.stageIDs }
            if sized, !self.stageIDs.isSubset(of: self.prepared) {
                // The rows ahead changed while it ran: the rest of them (a re-ask of what it sized
                // costs nothing).
                self.prepareAhead()
            }
            guard self.moveWaiting else { return }
            if self.rebuilding {
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.rebuild() } }
            } else {
                self.rebuild()
            }
        }
    }

    /// Holds the rows just past the window's end the reader heads to (``staged``): `leaving`, rows
    /// that just left the window, stay when they are among them; the rest of them are read back from
    /// disk now, off the main thread. Staged rows no longer ahead go to disk (when the disk doesn't
    /// have them) and out of memory.
    private func restage(leaving: [Item.ID: Item] = [:]) {
        guard let size = windowSize else { return }
        var ahead: [Item.ID] = []
        let count = PagedListMemory.readAhead(window: size)
        if headingOlder {
            if let last = windowIDs.last, let next = order.after(last) { ahead = order.ids(from: next, count: count) }
        } else if let first = windowIDs.first {
            var cursor = order.before(first)
            while let id = cursor, ahead.count < count {
                ahead.append(id)
                cursor = order.before(id)
            }
        }
        stageIDs = Set(ahead)
        aheadIDs = ahead
        var written: [Item] = []
        if !staged.isEmpty {
            for (id, value) in staged where !stageIDs.contains(id) && leaving[id] == nil {
                if dirty.remove(id) != nil { written.append(value) }
            }
            staged = staged.filter { stageIDs.contains($0.key) }
        }
        for (id, value) in leaving {
            if stageIDs.contains(id) {
                staged[id] = value
            } else if dirty.remove(id) != nil {
                written.append(value)
            }
        }
        if !written.isEmpty { spill?.write(written) }
        prepared.formIntersection(stageIDs)
        let unread = ahead.filter { staged[$0] == nil && values[$0] == nil && !inFlight.contains($0) }
        if !unread.isEmpty { readBack(unread) }
        prepareAhead()
    }

    /// Reads `ids` back from disk, off the main thread; ``landRead(_:_:)`` takes the answer.
    private func readBack(_ ids: [Item.ID]) {
        guard let spill else { return }
        inFlight.formUnion(ids)
        let run = readGeneration
        spill.read(ids) { [weak self] found in
            guard let self, run == self.readGeneration else { return }
            self.landRead(ids, found)
        }
    }

    /// A disk read's answer: the rows the window still wants take their values, the rows still
    /// ahead of it are staged (nothing shown changes, so nothing is published); a row changed while
    /// the read ran is not taken (its change is newer); a row the disk didn't have is dropped, so it
    /// is not asked for forever.
    private func landRead(_ asked: [Item.ID], _ found: [Item.ID: Item]) {
        inFlight.subtract(asked)
        let wanted = Set(windowIDs)
        var lost: [Item.ID] = []
        var again: [Item.ID] = []
        var shows = !reads.isDisjoint(with: asked)
        for id in asked {
            if staleReads.remove(id) != nil {
                // Read again for the rows ahead (the window's own are read again as it rebuilds).
                if stageIDs.contains(id), staged[id] == nil, values[id] == nil, order.contains(id) { again.append(id) }
                continue
            }
            guard values[id] == nil, staged[id] == nil, order.contains(id) else { continue }
            if let value = found[id] {
                if wanted.contains(id) {
                    values[id] = value
                    shows = true
                } else if stageIDs.contains(id) {
                    staged[id] = value
                }
            } else {
                lost.append(id)
            }
        }
        if !lost.isEmpty {
            for id in lost {
                order.remove(id)
                dirty.remove(id)
            }
            spill?.remove(lost)
            lostRows += lost.count
            shows = true
        }
        if !again.isEmpty { readBack(again) }
        if shows { rebuild() } else { prepareAhead() }
    }

    private func isFailed(_ edge: PagedListEdge) -> Bool {
        if case .failed = edge { return true }
        return false
    }

    private static func unique(_ items: [Item]) -> [Item] {
        var seen = Set<Item.ID>()
        return items.filter { seen.insert($0.id).inserted }
    }
}

extension PagedListModel where Item: Codable {
    /// A model that keeps about `memory`'s window of rows in memory and the rest on disk.
    public convenience init(direction: PagedListDirection, memory: PagedListMemory, loader: @escaping Loader) {
        let spill = memory.window == nil ? nil : PagedListSpill<Item>()
        self.init(direction: direction, window: memory.window, spill: spill.map { spill in
            Spill(write: { spill.write($0) }, read: { spill.read($0, done: $1) }, remove: { spill.remove($0) },
                  removeAll: { spill.removeAll() }, stats: { spill.stats($0) })
        }, loader: loader)
    }

    /// Reads `source` with a bounded window (``PagedListMemory``); a first page the source has on hand
    /// (``PagedListSource/firstPageNow()``) starts it loaded.
    public convenience init<Source: PagedListSource>(direction: PagedListDirection, source: Source, memory: PagedListMemory) where Source.Item == Item {
        self.init(direction: direction, memory: memory) { [weak source] cursor in
            guard let source else { throw CancellationError() }
            return try await source.page(after: cursor)
        }
        changeStream = { [weak source] in source?.changes() ?? AsyncStream { $0.finish() } }
        start(with: source.firstPageNow())
    }
}

extension Array where Element: Identifiable {
    /// This list (newest first) with `fresh`, a first page read again, in place of its head: the
    /// rows after the page's last row stay, so a reader in the older pages keeps them. Nil when the
    /// page doesn't reach a row this list has (more new rows than a page: the rest is unknown) or is
    /// the whole list (`hasMore` false).
    public func mergingFirstPage(_ fresh: [Element], hasMore: Bool) -> [Element]? {
        guard hasMore, let last = fresh.last, let at = firstIndex(where: { $0.id == last.id }), at + 1 < count else { return nil }
        let ids = Set(fresh.map(\.id))
        return fresh + self[(at + 1)...].filter { !ids.contains($0.id) }
    }
}
