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
    /// `data-metal-rows` on the page's `<html>`: `page` asks for its rows (webviews metalRows/asked.ts).
    static let attribute = "metal-rows"
    static let event = "cmux-metal-rows"

    private weak var side: AgentPaneMetalSide?
    private var feed: AgentPaneMetalPageFeed?
    /// Whether this pane's page was asked for its rows; nil before the first layout.
    private var asked: Bool?
    /// The list the view draws: 0 for kept rows. nil while the records path draws.
    private(set) var drawn: Int?
    /// The row the reader pressed, kept in its place on screen while the page's answer changes it.
    private var pressed: String?
    /// The chat of the page's newest rows that were not the pane's own yet.
    private var early: String?
    /// The transcript row and record each drawn row stands for, by its id.
    private var made: [String: AgentPaneMetalPlace.Row] = [:]
    /// How many of the page's changes the view drew, and what the last ones cost the main thread, ms (the debug state's).
    private(set) var changes = 0
    private(set) var costs: [Double] = []

    init(side: AgentPaneMetalSide) { self.side = side }

    /// Whether the view draws the page's rows, so the records path's are not drawn.
    var owns: Bool { drawn != nil }

    /// What each of the view's items draws, while they are the page's rows (``AgentPaneMetalPlace``).
    var drawnRows: [String: AgentPaneMetalPlace.Row] { owns ? made : [:] }

    // MARK: Asking the page

    /// Asks `pane`'s page for its rows, or stops asking, when `on` or the pick changed since the last layout.
    func ask(_ pane: AgentPaneView, on: Bool) {
        watchPick()
        let wants = on && AgentPaneMetalRowSource.current == .page && pane.page != nil
        guard wants != asked else { return }
        let first = asked == nil
        asked = wants
        drawn = nil
        guard wants || !first else { return }
        if wants, feed == nil {
            AgentPaneTailCache.shared.metalRows.useAppDisk()
            feed = AgentPaneMetalPageFeed(snapshots: AgentPaneTailCache.shared.metalRows) { [weak self] update in
                MainDelivery().run { self?.take(update) }
            }
        }
        pane.pageEvents?.onMetalRows = nil
        if wants, let feed {
            pane.pageEvents?.onMetalRows = { [weak pane] params in
                guard let post = params["batch"]?.stringValue else { return .null }
                let keeps = pane?.pageEvents?.keepsChatSnapshots() == true && AgentPaneTailCache.shared.acceptsTails
                let lost = await feed.take(post, keeps: keeps)
                return .object(["resync": .bool(lost)])
            }
        }
        pane.page?.setDocumentAttribute(Self.attribute, wants ? "page" : "off")
        pane.evaluateScript("window.dispatchEvent(new Event('\(Self.event)'));")
    }

    // MARK: Opening a chat

    /// Chat `session` opened in the pane. True when this draws it, now or in a moment: `records` runs if it turns out
    /// nothing is kept for it (the records path then draws it until the page posts).
    func open(_ session: String, otherwise records: @escaping @MainActor () -> Void) -> Bool {
        drawn = nil
        pressed = nil
        otherwise = nil
        guard asked == true, let feed else { return false }
        if let ready = AgentPaneTailCache.shared.metalRows.take(session) {
            Task { await feed.show(ready.rows, of: session) } // task-owner: the feed's copy of what the view draws now
            draw(.init(session: session, number: 0, change: .reset(ready.items, images: ready.images), icons: ready.icons,
                        rows: AgentPaneMetalPageFeed.made(ready.rows)), how: "launch")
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
        AgentPaneMetalSide.register(update.icons)
        switch change {
        case .reset(let items, _):
            made = update.rows
            // The records path's rows give way to the page's: the same chat under other ids.
            let reader = drawn == nil && !side.awaitingReset && side.place == nil
                ? AgentPaneMetalPlace.Reader(side.view.surface.viewport) : nil
            if drawn != update.number { side.step("rows \(how)") }
            drawn = update.number
            side.apply(change, newest: side.newestSeq, made: update.made)
            reader?.restore(among: items, rows: made, in: side.view.surface.viewport)
        case .ops(let ops, let kept):
            guard drawn == update.number else { return }
            made.merge(update.rows) { $1 }
            side.apply(.ops(ops, kept: kept ?? taken(by: ops)), newest: side.newestSeq, made: update.made)
        }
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
        switch verb {
        case "copy-code", "copy-shell", "copy-diff", "copy-message":
            if let side { AgentPaneMetalControls(pane: pane, view: side.view, feed: nil).run(action, item: item) }
        case "wrap", "wrap-diff":
            guard let feed else { return }
            // A message's code cards each have their own, named by the place their fence opens at.
            let card = Int(action.dropFirst(verb.count + 1))
            Task { await feed.wrap(item, card: card) } // task-owner: one press; its change is an update
        default:
            guard let feed else { return }
            // The press is the person's now; the page runs it a moment later.
            AgentPanePersonInput.record(pane.model.transport.gestures, sources: pane.eventSources)
            // task-owner: one press, sent to the page once its row's action is read
            Task { [weak self, weak pane] in
                guard let page = await feed.action(verb, on: item), let pane else { return }
                self?.pressed = item
                pane.evaluateScript(Self.press(page, on: item))
            }
        }
    }

    /// A press in the page on row `id`'s `action` (metalRows/asked.ts `onMetalPress`).
    static func press(_ action: String, on id: String) -> String {
        let detail = (try? JSONEncoder().encode(["id": id, "action": action])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return "window.dispatchEvent(new CustomEvent('\(event)', { detail: \(detail) }));"
    }

    // MARK: The pick

    /// Follows the pick from the first layout with a Metal side: a change loads the pane's page again, so either path
    /// starts from the chat's whole history.
    private var watcher: OwnedTask?

    private func watchPick() {
        guard watcher == nil else { return }
        let first = AgentPaneMetalRowSource.current
        // task-owner: this side's watcher of the Metal transcript rows pick, for the side's lifetime (DEBUG)
        watcher = Task { [weak self] in
            var last = first
            for await pick in ObservationStream({ AgentPaneMetalRowSource.current }) where pick != last {
                last = pick
                guard let side = self?.side, let pane = side.pane else { continue }
                side.startAgain(pane)
            }
        }.owned()
    }
}
#endif
