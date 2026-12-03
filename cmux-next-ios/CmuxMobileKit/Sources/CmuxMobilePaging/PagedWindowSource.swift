#if os(iOS)
import CmuxMobileDesign
import CmuxMobileLinkFFI
import Foundation

/// A ``PagedListSource`` over a Mac's list window, backed by the phone's paging core (Rust's
/// `PagedWindowCore`, cmux-mobile-paging): what each read lists, how a reply changes the rows and
/// when to read again are Rust's. This is glue: it sends the requests the core builds, hands the
/// replies back, and turns the core's edits into ``PagedListChange``s for the list's model.
///
/// A screen gives three things: how to send one `window` request over its list command and get the
/// command's whole reply (`send`), how to make a row from its body (`decode`, the row's JSON with
/// `digest` and `place`), and the row to draw while a body is on its way (`placeholder`). It tells
/// the source when the Mac said the list changed (``check(urgent:)``) and when the link came back
/// (``setLine(_:)``). The model tells it where the reader is (``reading(_:)``) and asks for pages.
///
/// ```swift
/// let source = PagedWindowSource<WorkspaceRow>(
///     list: .workspaces,
///     send: { window in try await link.command("list-workspaces", json: #"{"window": \#(window)}"#) },
///     decode: { body in try? WorkspaceRow(json: body.json) },
///     placeholder: { id in WorkspaceRow.placeholder(id: id) })
/// let model = PagedListModel(direction: .down, source: source, memory: .window(400))
/// // A `workspace.changed` event: read what changed, after the check spacing.
/// source.check()
/// ```
@MainActor
public final class PagedWindowSource<Item: Identifiable & Equatable & Sendable>: PagedListSource where Item.ID == String {
    /// Sends one `window` request (the JSON object to put under the list command's `window`) and
    /// returns the command's whole reply, as JSON.
    public typealias Send = @MainActor (_ windowJSON: String) async throws -> String

    public let core: PagedWindowCore
    private let send: Send
    private let decode: @MainActor (PagedBody) -> Item?
    private let placeholder: @MainActor (String) -> Item

    /// Bodies of rows held beside the list (needed rows, sticky rows a list does not draw): a
    /// screen that opens a row's page reads them here.
    public var onHeldBodies: (@MainActor ([PagedBody]) -> Void)?
    /// Every reply applied (its outcome, left rows, extras through `core.extrasJson()`).
    public var onApplied: (@MainActor (PagedApplied) -> Void)?
    /// This Mac answered without a window: it does not page this list. The screen keeps its
    /// whole-list path for it.
    public var onNotPaged: (@MainActor () -> Void)?
    /// The screen's event position (each event it applied counts one): a reply carries the
    /// position its read began at.
    public var position: @MainActor () -> UInt64 = { 0 }

    private var continuation: AsyncStream<[PagedListChange<Item>]>.Continuation?
    private var pending: [[PagedListChange<Item>]] = []
    /// The model has drawn a window (its first page landed).
    private var delivered = false
    /// Reads run one at a time, in order.
    private var tail: Task<Void, Never>?
    /// The model's older-edge cursors: each one new, so its repeated-cursor guard never stops a
    /// window that grows.
    private var cursors: UInt64 = 0
    /// A background read asked for and not started: the most it covers, and whether it skips the
    /// check spacing.
    private var wanted: PagedReadKind?
    private var wantedUrgent = false
    private var pump: Task<Void, Never>?

    public init(
        list: PagedListKind,
        page: Int = 40,
        send: @escaping Send,
        decode: @escaping @MainActor (PagedBody) -> Item?,
        placeholder: @escaping @MainActor (String) -> Item
    ) {
        core = PagedWindowCore(list: list, page: UInt32(clamping: page))
        self.send = send
        self.decode = decode
        self.placeholder = placeholder
    }

    /// A source over a list keyed `idKey` (rows' id field), sticky rows drawn first when
    /// `stickyFirst`.
    public init(
        idKey: String,
        stickyFirst: Bool,
        page: Int = 40,
        send: @escaping Send,
        decode: @escaping @MainActor (PagedBody) -> Item?,
        placeholder: @escaping @MainActor (String) -> Item
    ) {
        core = PagedWindowCore.custom(idKey: idKey, stickyFirst: stickyFirst, page: UInt32(clamping: page))
        self.send = send
        self.decode = decode
        self.placeholder = placeholder
    }

    // MARK: PagedListSource

    public func page(after cursor: String?) async throws -> PagedListPage<Item> {
        try await serial { [self] in
            if cursor == nil, core.loaded() {
                // A new model (or one with no rows left) reads the window from the start.
                _ = core.reset()
                delivered = false
            }
            for _ in 0..<2 {
                // Reads run one at a time here, so none is in flight in the core.
                guard let read = core.begin(kind: cursor == nil ? .first : .page, position: position(), nowMs: Self.now) else {
                    throw PagedWindowSourceError.reply("a read was already in flight")
                }
                let applied = try await exchange(read)
                switch applied.outcome {
                case .applied, .unchanged:
                    let page = take(applied, kind: read.kind)
                    delivered = true
                    return PagedListPage(items: page, nextCursor: nextCursor())
                case .dropped:
                    // The line changed under the read: read again over the new one.
                    continue
                case .notPaged:
                    onNotPaged?()
                    throw PagedWindowSourceError.notPaged
                case .reset(let why), .failed(let why):
                    _ = take(applied, kind: read.kind)
                    throw PagedWindowSourceError.reply(why)
                }
            }
            throw PagedWindowSourceError.reply("the link changed twice during one read")
        }
    }

    public func changes() -> AsyncStream<[PagedListChange<Item>]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [PagedListChange<Item>].self)
        self.continuation?.finish()
        self.continuation = continuation
        for batch in pending { continuation.yield(batch) }
        pending = []
        return stream
    }

    public func reading(_ id: String?) {
        follow(core.reading(row: id))
    }

    public func refreshInPlace() async throws -> Bool {
        guard core.loaded(), delivered else { return false }
        try await serial { [self] in
            guard let read = core.begin(kind: .refresh, position: position(), nowMs: Self.now) else { return }
            let applied = try await exchange(read)
            _ = take(applied, kind: read.kind)
        }
        return true
    }

    // MARK: What the screen tells it

    /// The Mac said the list changed (or the screen came back): a check, after the check spacing
    /// unless `urgent`.
    public func check(urgent: Bool = false) {
        follow(PagedWant(read: .check, urgent: urgent))
    }

    /// The line the list's command goes over now: a reconnect is a new line.
    public func setLine(_ line: UInt64) {
        follow(core.setLine(line: line))
    }

    /// The ids the window must hold (`["workspaces": [...], "surfaces": [...]]`).
    public func setNeed(_ need: [String: [String]]) throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: need, options: [.sortedKeys]), as: UTF8.self)
        follow(try core.setNeed(needJson: json))
    }

    /// The list's own request fields (`query`, `filter`, `shape`, ...), as one JSON object.
    public func setParams(json: String) throws {
        follow(try core.setParams(paramsJson: json))
    }

    /// A held row entered or left Needs You on the phone's own evidence: it moves now, and a check
    /// confirms it.
    public func needsYou(_ id: String, _ on: Bool) {
        let local = core.needsYou(row: id, on: on)
        emit(listChanges(local.edits, bodies: [:]))
        follow(local.next)
    }

    /// Where a held row is: a sticky reason, the prefix, or a needed row (for a section header).
    public func place(of id: String) -> PagedRowPlace? {
        core.placeOf(id: id)
    }

    /// Returns once no read runs or waits to start (tests, and a screen that needs the window
    /// current before it acts).
    public func idle() async {
        while true {
            if let pump {
                await pump.value
                continue
            }
            await tail?.value
            if pump == nil { return }
        }
    }

    // MARK: Reads

    /// Runs `body` after every read before it.
    private func serial<T: Sendable>(_ body: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            return try await body()
        }
        tail = Task { @MainActor in _ = try? await task.value }
        return try await task.value
    }

    private func nextCursor() -> String? {
        guard core.more() else { return nil }
        cursors &+= 1
        return "w:\(cursors)"
    }

    /// Sends `read` and applies the reply; a read that got no reply is failed in the core.
    private func exchange(_ read: PagedRead) async throws -> PagedApplied {
        let reply: String
        do {
            reply = try await send(read.windowJson)
        } catch {
            follow(core.fail(seq: read.seq))
            throw error
        }
        let applied = core.apply(seq: read.seq, replyJson: reply)
        onApplied?(applied)
        return applied
    }

    /// Hands a reply's edits to the model, and its held bodies to the screen; returns the page's
    /// rows for a page read.
    private func take(_ applied: PagedApplied, kind: PagedReadKind) -> [Item] {
        var bodies: [String: PagedBody] = [:]
        for body in applied.bodies { bodies[body.id] = body }
        var batch = listChanges(applied.edits, bodies: bodies)
        let page = applied.page.map { id in bodies[id].flatMap(decode) ?? placeholder(id) }
        if applied.bodies.contains(where: { $0.place != .prefix }) {
            let drawn = Set(core.drawn())
            let held = applied.bodies.filter { !drawn.contains($0.id) }
            if !held.isEmpty { onHeldBodies?(held) }
        }
        if kind != .page, kind != .first || delivered {
            // Not a page the model reads itself: its older edge follows the window here.
            batch.append(.olderEdge(cursor: nextCursor()))
        }
        emit(batch)
        follow(applied.next)
        return kind == .page || (kind == .first && !delivered) ? page : []
    }

    /// The core's edits as the model's changes: inserted rows take their bodies, or a placeholder
    /// until a read brings one.
    private func listChanges(_ edits: [PagedEdit], bodies: [String: PagedBody]) -> [PagedListChange<Item>] {
        PagedListChange.changes(of: edits, value: { [self] id in bodies[id].flatMap(decode) }, placeholder: { [self] id in placeholder(id) })
    }

    private func emit(_ batch: [PagedListChange<Item>]) {
        guard !batch.isEmpty else { return }
        if let continuation { continuation.yield(batch) } else { pending.append(batch) }
    }

    /// Starts the read `want` asks for in the background: at once when urgent, else after the
    /// check spacing. Reads asked for meanwhile join it.
    private func follow(_ want: PagedWant) {
        guard let kind = want.read else { return }
        wanted = wanted.map { Self.rank($0) >= Self.rank(kind) ? $0 : kind } ?? kind
        wantedUrgent = wantedUrgent || want.urgent
        guard pump == nil else { return }
        pump = Task { @MainActor [weak self] in
            await self?.drain()
            self?.pump = nil
        }
    }

    private func drain() async {
        while wanted != nil {
            let delay = core.checkDelay(urgent: wantedUrgent, nowMs: Self.now)
            if delay > 0 {
                // The check spacing: events within it share one read.
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard let kind = wanted else { return }
            wanted = nil
            wantedUrgent = false
            // Nothing to check before the model's first page; a reset window reads again.
            guard delivered else { continue }
            try? await serial { [self] in
                guard let read = core.begin(kind: kind, position: position(), nowMs: Self.now) else { return }
                let applied = try await exchange(read)
                switch applied.outcome {
                case .notPaged: onNotPaged?()
                default: _ = take(applied, kind: read.kind)
                }
            }
        }
    }

    private static func rank(_ kind: PagedReadKind) -> Int {
        switch kind {
        case .band: 0
        case .check: 1
        case .page: 2
        case .refresh: 3
        case .first: 4
        }
    }

    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
}

extension PagedListChange where Item.ID == String {
    /// The paging core's edits (a window's, or the Feed merge's) as a PagedList model's changes.
    /// An inserted row takes `value(id)`, else `placeholder(id)`; an update lists only the rows
    /// `value` gives.
    @MainActor
    public static func changes(
        of edits: [PagedEdit],
        value: (String) -> Item?,
        placeholder: (String) -> Item
    ) -> [PagedListChange<Item>] {
        edits.compactMap { edit in
            switch edit {
            case .remove(let ids):
                return .remove(ids)
            case .insert(let ids, let after):
                let items = ids.map { value($0) ?? placeholder($0) }
                if let after { return .insert(items, after: after) }
                return .newest(items)
            case .move(let id, let after):
                return .move(id, after: after)
            case .update(let ids):
                let items = ids.compactMap(value)
                return items.isEmpty ? nil : .update(items)
            }
        }
    }
}

public enum PagedWindowSourceError: Error, Equatable, Sendable {
    /// This Mac does not page this list (its reply has no `window`).
    case notPaged
    /// The reply could not be applied; the window reads again from the start.
    case reply(String)
}
#endif
