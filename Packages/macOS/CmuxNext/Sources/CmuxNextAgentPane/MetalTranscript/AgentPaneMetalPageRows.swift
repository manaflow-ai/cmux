import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextCompat
import CmuxNextIcons
import CmuxNextWakeups
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// A Metal side whose rows are the page's own (``AgentPaneMetalRowSource/page``): asks the pane's page for them, draws them
/// as they come (``AgentPaneMetalPageFeed``), and sends a press on one back to the page, which owns every fold and button.
/// Hover, press looks, selection and Wrap lines stay here.
///
/// Until the page posts, the view shows the rows kept from the chat's last opening (``AgentPaneMetalRowSnapshots``), or the
/// records path's when there are none; the page's rows then take their place, the reader kept on the row they were reading.
@MainActor
final class AgentPaneMetalPageRows {
    /// `data-metal-rows` on the page's `<html>`: `page` asks for its rows, `md` for its replies as it read them (webviews
    /// metalRows/asked.ts).
    static let attribute = "metal-rows"
    static let asks = "page md"
    static let event = "cmux-metal-rows"

    private(set) weak var side: AgentPaneMetalSide?
    private var feed: AgentPaneMetalPageFeed?
    /// Whether this pane's page was asked for its rows; nil before the first layout.
    private var asked: Bool?
    /// The list the view draws: 0 for kept rows. nil while the records path draws.
    private(set) var drawn: Int?
    /// The row the reader pressed, kept in its place on screen while the page's answer changes it.
    private var pressed: String?
    /// The chat of the page's newest rows that were not the pane's own yet.
    private var early: String?
    /// What the view calls the buttons the page was told of a press on, by their row and the page's name for them.
    var sent: [[String]: String] = [:]
    /// The transcript row and record each drawn row stands for, by its id.
    private var made: [String: AgentPaneMetalPlace.Row] = [:]
    /// The rows of the page's list with something it asks for only once the reader is near, and those it was told of.
    private var asking: Set<String> = [], told: Set<String> = []
    /// What the page was last told of whether the reader is at the chat's end, since its newest list.
    private var following: Bool?
    private lazy var ink = AgentPaneMetalPageAsk("agent-pane.metal.page-ink", AgentPaneMetalPageInkless.places) { [weak self] in self?.drew() }
    private lazy var equations = AgentPaneMetalPageAsk("agent-pane.metal.page-equations", AgentPaneMetalPageEquations.wanted) { [weak self] in self?.drew() }
    private let readerRow = AgentPaneMetalReaderRow(), topRow = AgentPaneMetalTopRow(), editor = AgentPaneMetalPageEditor(), unread = AgentPaneMetalPageUnread(), notes = AgentPaneMetalPageNotes()
    let live = AgentPaneMetalPageLive()
    /// How many of the page's changes the view drew, and what the last ones cost the main thread, ms (the debug state's).
    private(set) var changes = 0
    private(set) var costs: [Double] = []
    /// How long the page's list may take to have the row the reader is on, before it is drawn without it.
    private static let patience: Duration = .seconds(10)
    private let patienceEnds = DemandTimer(owner: "agent-pane.metal.page-rows")
    /// The page's list that waits for that row, and the last one that was drawn without it.
    private var waiting: Int?, waited: Int?
    /// The last answer to the feed about that list, on its way.
    private(set) var settling: Task<Void, Never>?
    /// The last right click's wait for the page, and what shows its menu in place of the screen (AgentPaneMetalPageMenu.swift).
    var menuWait: Task<Void, Never>?, showMenu: (@MainActor (NSMenu) -> Void)?

    init(side: AgentPaneMetalSide) { self.side = side }

    /// Whether the view draws the page's rows, so the records path's are not drawn.
    var owns: Bool { drawn != nil }

    /// What each of the view's items draws, while they are the page's rows (``AgentPaneMetalPlace``).
    var drawnRows: [String: AgentPaneMetalPlace.Row] { owns ? made : [:] }

    // MARK: Asking the page

    /// Asks `pane`'s page for its rows, or stops asking, when `on` or the pick changed since the last layout.
    func ask(_ pane: AgentPaneView, on: Bool) {
        watchPick()
        let wants = on && side?.picks.rows == .page && pane.page != nil
        guard wants != asked else { return }
        let first = asked == nil
        asked = wants
        drawn = nil
        editor.forget(); unread.forget(); notes.forget(side?.view); live.forget(side)
        guard wants || !first else { return }
        if wants, feed == nil {
            AgentPaneTailCache.shared.metalRows.useAppDisk()
            feed = AgentPaneMetalPageFeed(snapshots: AgentPaneTailCache.shared.metalRows) { [weak self] update in
                MainDelivery().run { self?.take(update) }
            } pictures: { [weak self] pictures in
                MainDelivery().run { self?.take(pictures) }
            }
        }
        pane.pageEvents?.onMetalRows = nil
        if wants, let feed {
            pane.pageEvents?.onMetalRows = { [weak pane, weak side, weak keys = side?.keys] params in
                guard let post = params["batch"]?.stringValue else {
                    let says = { (what: String) in params[what]?.boolValue == true }
                    if says("gaveUp") { side?.giveUp() }
                    if let copied = params["copied"] { side?.rows.copied(copied) }
                    if let drew = params["live"] { side?.rows.live.heard(drew, side) }
                    keys?.hear(jump: says("jump"), copy: says("copy"), pressed: says("pressed"))
                    return .null
                }
                let keeps = pane?.pageEvents?.keepsChatSnapshots() == true && AgentPaneTailCache.shared.acceptsTails
                let lost = await feed.take(post, keeps: keeps)
                return .object(["resync": .bool(lost)])
            }
        }
        pane.page?.setDocumentAttribute(Self.attribute, wants ? Self.asks : "off")
        pane.evaluateScript("window.dispatchEvent(new Event('\(Self.event)'));")
    }

    // MARK: Opening a chat

    /// Chat `session` opened in the pane. True when this draws it, now or in a moment: `records` runs if it turns out
    /// nothing is kept for it (the records path then draws it until the page posts).
    func open(_ session: String, otherwise records: @escaping @MainActor () -> Void) -> Bool {
        drawn = nil
        pressed = nil
        sent = [:]
        otherwise = nil
        waiting = nil
        waited = nil
        patienceEnds.cancel()
        side?.view.setFind(nil)
        guard asked == true, let feed else { return false }
        if let ready = AgentPaneTailCache.shared.metalRows.take(session) {
            Task { await feed.show(ready.rows, of: session) } // task-owner: the feed's copy of what the view draws now
            let kept = AgentPaneTailCache.shared.metalRows
            draw(.init(session: session, number: 0, change: .reset(ready.items, images: ready.images),
                        rows: AgentPaneMetalPageFeed.made(ready.rows), colors: kept.colors, look: kept.look, equations: kept.equations.layouts), how: "launch")
            return true
        }
        // Known to hold nothing: the records path draws the chat in this turn.
        guard AgentPaneTailCache.shared.metalRows.mayHold(session) || drawsAlready(session) else { return false }
        otherwise = records
        opening?.cancel()
        // task-owner: one read of the chat's kept rows, dropped when another chat opens; its answer is an update
        opening = Task { await feed.open(session) }
        return true
    }

    private var otherwise: (@MainActor () -> Void)?
    /// The kept rows of the chat opened last, on their way to the view.
    private(set) var opening: Task<Void, Never>?

    /// The page posted rows of chat `session` before the pane opened it.
    private func drawsAlready(_ session: String) -> Bool {
        early.map { AgentPaneMetalPageBatch.shows($0, session: session) } ?? false
    }

    // MARK: Drawing

    /// Draws one of the feed's changes, when it is of the chat the pane shows.
    func take(_ update: AgentPaneMetalPageFeed.Update) {
        guard asked == true, let side, side.on else { return }
        guard AgentPaneMetalPageBatch.shows(update.session, session: side.seeded) else { early = update.session; return }
        early = nil
        guard update.change != nil else {
            defer { otherwise = nil }
            otherwise?()
            return
        }
        otherwise = nil
        draw(update, how: update.number == 0 ? "kept" : "page")
    }

    private func draw(_ update: AgentPaneMetalPageFeed.Update, how: String) {
        guard let side, let change = update.change else { return }
        let began = ContinuousClock.now
        defer { note(ContinuousClock.now - began) }
        side.wear(update.colors, look: update.look)
        if !update.equations.isEmpty { side.view.surface.setEquations(update.equations) }
        switch change {
        case .reset(let items, _):
            let viewport = side.view.surface.viewport
            // Another list of the chat takes the place of what the view draws, with the reader on their row.
            let moves = drawn != update.number && !side.awaitingReset && side.place == nil && !viewport.followsBottom
            let place = moves ? AgentPaneMetalPlace.anchor(in: viewport, rows: drawnRows) : nil
            let found = place.map { AgentPaneMetalPlace.find($0, in: items, rows: update.rows) }
            if let place, found == .notYet, waited != update.number, !update.sent, update.go?.isAsked != true { return wait(for: place, in: update.number) }
            waiting = nil
            patienceEnds.cancel()
            let document = side.view.surface.document
            let top = place.map { _ in document.items[Int(document.blocks[viewport.anchorBlock].item)].id }
            made = update.rows
            if drawn != update.number { (told, following, asksPictures) = ([], nil, !wanted.isEmpty); ink.restart(); equations.restart(); readerRow.forget(); topRow.forget(); unread.forget(); live.forget(side) }
            asking = []
            // The records path's rows give way to the page's: the same chat under other ids.
            let reader = drawn == nil && moves ? AgentPaneMetalPlace.Reader(viewport) : nil
            if drawn != update.number { side.step("rows \(how)") }
            drawn = update.number
            side.apply(change, newest: side.newestSeq, made: update.made)
            if reader?.restore(among: items, rows: made, in: viewport) != true, let place, let found, !items.contains(where: { $0.id == top }) {
                switch found {
                case .row(let index), .seq(let index): viewport.setTop(item: index, within: place.offset)
                case .notYet: viewport.setOffset(0, byReader: false) // the list starts under the reader's row
                }
            }
        case .ops(let ops, let kept):
            guard drawn == update.number else {
                // Sent while the list waits for the row they were on: they are not going back to it.
                if update.sent, waiting == update.number { side.followEnd(); takeAsItIs() }
                return
            }
            made.merge(update.rows) { $1 }
            side.apply(.ops(ops, kept: kept ?? taken(by: ops) ?? editor.taken(by: ops)), newest: side.newestSeq, made: update.made)
        }
        side.view.surface.viewport.goesOn = update.goesOn
        unread.took(update.since)
        // Their own prompt: React goes to the latest message with a send, even scrolled up (VirtualTranscript `sendMoves`).
        if update.sent { side.followEnd() }
        if let find = update.find { side.view.setFind(find.look) }
        if let new = update.notes { notes.took(new, side) }
        if let go = update.go { side.show(go) }
        // Rows kept from the last opening are not in the page's list: it is asked about its own.
        if update.number != 0 { asking.formUnion(update.asks.subtracting(told)) }
    }

    /// The page's list `number` does not have the row the reader is on yet: a page loads a chat from its end, so a reader at
    /// its top was put near the end by the list's first part (verify 768eb1fe). What the view draws stays until the list has
    /// it, the reader goes to the end, or ``patience`` ends.
    private func wait(for place: AgentPaneScrollAnchor, in number: Int) {
        guard let feed else { return }
        if waiting != number {
            waiting = number
            side?.step("rows wait")
            patienceEnds.schedule(after: Self.patience) { @MainActor [weak self] in self?.takeAsItIs() }
        }
        settling = Task { await feed.hold(place, list: number) } // task-owner: one answer to the feed; the list comes again as an update
    }

    private func takeAsItIs() {
        guard let number = waiting, let feed else { return }
        waiting = nil
        waited = number
        patienceEnds.cancel()
        settling = Task { await feed.release() } // task-owner: one answer to the feed; the list comes as an update
    }

    /// After a frame: tells the page which of the rows that wait for it are within a screen of the view, once each. It then
    /// asks what they need, and posts what the answers change.
    func drew() {
        if waiting != nil, side?.view.surface.viewport.followsBottom == true { takeAsItIs() }
        guard let side, let pane = side.pane else { return }
        let viewport = side.view.surface.viewport, document = side.view.surface.document
        tell(pane, viewport)
        editor.drew(side, pane)
        notes.drew(side, pane)
        live.drew(side, pane)
        if side.isSolo { unread.drew(side.view, pane) }
        if drawn.map({ $0 != 0 }) == true {
            if let code = ink.next(viewport, changes: changes) { pane.evaluateScript(Self.asks(for: code)) }
            if let math = equations.next(viewport, changes: changes) { pane.evaluateScript(Self.asks(for: math)) }
        }
        // Rows kept from the last opening are drawn before the page has any: it is asked once it draws its own.
        if asksPictures, let drawn, drawn != 0 {
            asksPictures = false
            pane.evaluateScript(Self.asks(for: wanted))
        }
        guard !asking.isEmpty, document.blockCount > 0 else { return }
        let first = document.heights.block(at: max(0, viewport.offset - viewport.height)).index
        let last = document.heights.block(at: min(max(0, document.totalHeight - 1), viewport.offset + 2 * viewport.height)).index
        let near = (Int(document.blocks[first].item)...Int(document.blocks[last].item)).map { document.items[$0].id }.filter(asking.contains)
        guard !near.isEmpty else { return }
        asking.subtract(near)
        told.formUnion(near)
        pane.evaluateScript(near.map { Self.press("near", on: $0) }.joined(separator: "\n"))
    }

    /// The pictures of prompts near the reader that the page has not given yet, by id, and whether it is to be asked again: each
    /// ask takes the place of the one before, so it names them all.
    private var wanted: [String] = [], asksPictures = false

    func want(picture id: String) {
        guard !wanted.contains(id) else { return }
        wanted.append(id)
        asksPictures = true
    }

    private func take(_ pictures: [AgentPaneMetalPageBatch.Picture]) {
        wanted.removeAll { id in pictures.contains { $0.id == id } }
        guard let side, let pane = side.pane else { return }
        AgentPaneMetalPictures(pane: pane, view: side.view).take(pictures)
    }

    /// Tells the page whether its Jump to latest shows (metalRows/AppJump.tsx), by its own rule: once the chat's end is past
    /// ``AgentPaneMetalSolo/jumpDistance`` below the view, until the reader is there or on the way.
    private func tell(_ pane: AgentPaneView, _ viewport: TranscriptViewport) {
        guard let drawn, drawn != 0 else { return }
        let near = viewport.maxOffset - viewport.offset <= AgentPaneMetalSolo.jumpDistance
        let now = viewport.isEndBound || viewport.isAtEnd || near && following != false && !viewport.goesOn
        if now != following {
            following = now
            pane.evaluateScript("window.dispatchEvent(new CustomEvent('\(Self.event)', { detail: { following: \(now) } }));")
        }
        // At the end Find starts from the end, whatever row that is.
        if !now { readerRow.drew(viewport) { [weak self, weak pane] in pane?.evaluateScript(Self.at(self?.made[$0]?.row ?? $0)) } }
        guard !now, side?.isSolo == true else { return topRow.forget() }
        topRow.drew(viewport, row: { [weak self] in self?.made[$0]?.row }) { [weak pane] in pane?.evaluateScript(Self.at($0)) }
    }

    private func note(_ cost: Duration) {
        changes += 1
        if costs.count == 512 { costs.removeFirst() }
        costs.append(Double(cost.components.seconds) * 1000 + Double(cost.components.attoseconds) / 1e15)
    }

    /// Where each live side's rows come from, for `debug.metal_transcript`'s state.
    static var states: [String] {
        AgentPaneMetalSide.panes.compactMap { AgentPaneMetalSide.side(of: $0, create: false)?.rows }.map { rows in
            guard let drawn = rows.drawn else { return "records" }
            let sorted = rows.costs.sorted(), at = { (part: Double) in sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * part)] }
            return String(format: "page list %d, %d rows, %d changes, ms p50 %.2f p95 %.2f max %.2f", drawn, rows.side?.view.surface.document.items.count ?? 0,
                          rows.changes, at(0.5), at(0.95), at(1))
        }
    }

    /// The pressed row, when `ops` change it or the row under it: the page's answer to the press.
    private func taken(by ops: [AgentPaneMetalRecords.Op]) -> String? {
        guard let pressed, let side, let index = side.view.surface.document.items.firstIndex(where: { $0.id == pressed }) else { return nil }
        let answers = ops.contains { op in
            if case .splice(let range, _) = op { range.lowerBound <= index + 1 && range.upperBound >= index } else { false }
        }
        guard answers else { return nil }
        self.pressed = nil
        return pressed
    }

    // MARK: Presses

    /// Runs the control `action` drawn on row `item`: the page's own, as a press in it, or this side's.
    func run(_ action: String, item: String, pane: AgentPaneView) {
        let verb = String(action.prefix { $0 != ":" })
        // A message's code cards each have their own Wrap lines, named by the place their fence opens at.
        if verb == "wrap", let card = Int(action.dropFirst(verb.count + 1)) {
            Task { await feed?.wrap(item, card: card) } // task-owner: one press; its change is an update
            return
        }
        if verb == "source" {
            Task { await feed?.turn(item) } // task-owner: one press; its change is an update
            return
        }
        let own = { [weak side] in if let side { AgentPaneMetalControls(pane: pane, view: side.view, feed: nil).run(action, item: item) } }
        switch verb {
        case "copy-code", "copy-diff": own()
        case "copy-shell":
            // task-owner: one press; it ends with its copy
            Task { [feed, weak side] in if let text = await feed?.output(of: item), AgentPaneMetalControls.copy(text) { side?.view.did(action, ofItem: item) } }
        // In a message the page read: a chip's own action, given back as the page wrote it, and a table's or a card's.
        case "press" where action.hasPrefix("press:note:"):
            side?.view.scrollToNote(String(action.dropFirst("press:note:".count)), inItem: item)
        case "press", "block":
            AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
            send(verb == "press" ? String(action.dropFirst("press:".count)) : action, for: action, on: item, to: pane)
        case "picture-load":
            guard let side else { return }
            AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
            AgentPaneMetalPictures(pane: pane, view: side.view).load(String(action.dropFirst(verb.count + 1)), clicked: true)
        case "picture": pane.evaluateScript(Self.press(action, on: item))
        case "copy-message":
            guard let feed else { return own() }
            AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
            // task-owner: one press, the page's when it read the message, else the app's
            Task { [weak self, weak pane] in
                guard let page = await feed.action(verb, on: item) else { return own() }
                self?.send(page, for: action, on: item, to: pane)
            }
        default:
            guard let feed else { return }
            // The press is the person's now; the page runs it a moment later.
            AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
            let option = NSEvent.modifierFlags.contains(.option), from = side.flatMap { side in side.view.controlFrame.map { Self.onPage($0, of: side.view, in: pane) } }
            // task-owner: one press, sent to the page once its row's action is read
            Task { [weak self, weak pane] in
                guard let page = await (verb == "unfold" ? feed.unfold(item) : feed.action(verb, on: item)) else { return }
                let opens = await feed.opens(page, on: item, withOption: option)
                self?.pressed = item
                self?.send(page, for: action, on: item, from: opens ? from : nil, to: pane)
                // Its editor has the page's focus before it shows.
                if page == "edit" { pane?.focusChat() }
            }
        }
    }

    // MARK: The pick

    /// Follows the pick from the first layout with a Metal side: a change loads the pane's page again, so either path
    /// starts from the chat's whole history.
    private var watcher: OwnedTask?

    private func watchPick() {
        guard watcher == nil, let picks = side?.picks else { return }
        let first = picks.rows
        // task-owner: this side's watcher of the Metal transcript rows pick, for the side's lifetime (DEBUG)
        watcher = Task { [weak self] in
            var last = first
            for await pick in ObservationStream({ picks.rows }) where pick != last {
                last = pick
                guard let side = self?.side, let pane = side.pane else { continue }
                side.startAgain(pane)
            }
        }.owned()
    }
}
#endif
