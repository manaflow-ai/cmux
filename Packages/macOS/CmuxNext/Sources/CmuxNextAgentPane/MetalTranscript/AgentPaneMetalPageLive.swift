import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextSettings
import CmuxNextWakeups
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The cards only the page can draw: previews of HTML and SVG, tours, render cards (metalRows/AppLive.tsx). Metal keeps each one's
/// room in its reply. While the transcript rests, the page draws the card in a layer over its own transcript, at that room, and the
/// Metal view leaves it open there, so the card runs, scrolls and is clicked as in React's transcript. While the transcript moves the
/// room is shut and Metal draws its last picture of the card (``AgentPaneMetalLivePictures``), so the card goes with the words.
@MainActor
final class AgentPaneMetalPageLive {
    nonisolated struct Place: Encodable, Equatable {
        var id: String, x: Double, y: Double, w: Double
        /// The top and bottom of what shows of it, in a box that scrolls by itself.
        var shows: [Double]?
    }
    /// `n` grows by one each time: the page says which of them it drew at.
    private nonisolated struct Said: Encodable { var n: Int, rests: Bool, at: [Place] }

    /// How long the transcript stands still before the page is told, and how long the cards then have to load what they show
    /// before they are pictured.
    private static let rest: Duration = .milliseconds(120), settle: Duration = .milliseconds(300)
    private let resting = DemandTimer(owner: "agent-pane.metal.live-rest"), settling = DemandTimer(owner: "agent-pane.metal.live-picture")

    private(set) var pictures = AgentPaneMetalLivePictures()
    /// The cards near the reader as the last frame had them, and where that is on the page.
    private var cards: [TranscriptSurface.LiveCard] = [], places: [Place] = []
    /// Where the page was last told they are.
    private var told: [Place] = []
    private var n = 0, rests = false
    /// Those the page has drawn in their place, so the view leaves them to it.
    private var open: Set<String> = []

    /// `side`'s view drew a frame in `pane`.
    func drew(_ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        // Side by side the page's own transcript has them.
        guard side.isSolo else { return forget(side) }
        pictures.wear(side.view)
        cards = side.view.surface.liveCards
        let now = cards.map { card in
            let at = AgentPaneMetalPageRows.onPage(card.rect, of: side.view, in: pane)
            let shows = card.shows.map { range in
                let part = AgentPaneMetalPageRows.onPage(CGRect(x: card.rect.minX, y: range.lowerBound, width: card.rect.width, height: range.upperBound - range.lowerBound), of: side.view, in: pane)
                return [part[1], part[1] + part[3]]
            }
            return Place(id: card.id, x: at[0], y: at[1], w: at[2], shows: shows)
        }
        guard now != places else {
            // It stands where it did, as tall as the page says now.
            if !pane.holdsPageAway, !openings(in: side.view).allSatisfy(side.view.openings.contains) { cut(side, pane) }
            return
        }
        places = now
        // One more card further down moves none.
        if rests, !told.allSatisfy(now.contains) {
            rests = false
            open = []
            settling.cancel()
            cut(side, pane)
            say([], to: pane)
        }
        resting.schedule(after: Self.rest) { @MainActor [weak self, weak side] in
            if let self, let side, let pane = side.pane { self.stands(pane) }
        }
    }

    private func stands(_ pane: AgentPaneView) {
        guard !rests || told != places else { return }
        rests = true
        say(places, to: pane)
    }

    private func say(_ at: [Place], to pane: AgentPaneView) {
        n += 1
        told = at
        pane.evaluateScript(AgentPaneMetalPageRows.says(["live": Said(n: n, rests: rests, at: at)]))
    }

    /// The page drew the cards of its last word from here.
    func heard(_ said: JSONValue, _ side: AgentPaneMetalSide?) {
        guard let side, let pane = side.pane, rests, said["n"]?.intValue == n else { return }
        let drawn = (said["drawn"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
        open.formUnion(drawn.filter { id in told.contains { $0.id == id } })
        cut(side, pane)
        guard !open.isEmpty else { return }
        settling.schedule(after: Self.settle) { @MainActor [weak self, weak side] in
            guard let self, let side, let pane = side.pane, self.rests else { return }
            let turn = self.n
            await self.pictures.take(self.cards.filter { self.open.contains($0.id) }, side, pane) { self.rests && self.n == turn }
        }
    }

    /// Another page, or none, that was told nothing and draws nothing yet.
    func forget(_ side: AgentPaneMetalSide?) {
        resting.cancel()
        settling.cancel()
        (cards, places, told, rests) = ([], [], [], false)
        guard !open.isEmpty else { return }
        open = []
        if let side, let pane = side.pane { cut(side, pane) }
    }

    /// What of `view` the page draws now.
    func openings(in view: MetalTranscriptNSView) -> [MetalTranscriptNSView.Opening] {
        cards.filter { open.contains($0.id) }.compactMap { card in
            guard let shown = card.opening.map({ view.inView($0).intersection(view.bounds) }), !shown.isEmpty else { return nil }
            return .init(rect: shown)
        }
    }

    /// The box the wheel over a card scrolls, by its key (nil: the transcript), since when: a gesture scrolls one thing to its end.
    private var wheel: (card: String, box: String?, at: ContinuousClock.Instant)?
    private static let gesture: Duration = .milliseconds(150)

    /// The reader's wheel over card `id`, which had no use for it: scrolls what a wheel over the rows beside it does.
    func scroll(by delta: Double, over id: String, notch: Bool, in view: MetalTranscriptNSView, now: ContinuousClock.Instant = .now) {
        let last = wheel.flatMap { !notch && $0.card == id && now - $0.at < Self.gesture ? $0 : nil }
        let box = last.map { $0.box } ?? view.surface.box(ofLiveCard: id, by: delta)
        wheel = (id, box, now)
        guard let box else { return view.scroll(by: delta, notch: notch) }
        view.surface.scrollBox(box, by: delta)
        view.setNeedsRedraw()
    }

    private func cut(_ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        side.cutOverlays(pane)
        pane.applyNativeRects()
    }
}
#endif
