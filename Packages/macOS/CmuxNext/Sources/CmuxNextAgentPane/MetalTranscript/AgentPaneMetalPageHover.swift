import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The page's hover cards (a link's, a pull request's, a chat's) while the app draws the transcript: the app says which link or chip
/// the pointer is on and where that is, and the page brings its own card up beside it, over the app (webviews metalRows/AppHover.tsx).
@MainActor
final class AgentPaneMetalPageHover {
    /// Where the pointer is, in the page's pixels, what it is on that the page has a card for, and where what a card is up for is now.
    /// `still`: it did not move, what is under it did.
    private nonisolated struct Pointer: Encodable, Equatable { var x: Double, y: Double, down: Bool?, still: Bool?, on: Place?, card: Place? }
    /// `press`: what a click there does. `from`: its box. `foot`: how far down the words it is among go.
    private nonisolated struct Place: Encodable, Equatable { var id: String, key: String, press: String, from: [Double], foot: Double }

    /// A link or a chip, and where the page was last told it is.
    private typealias Told = (id: TranscriptAnchor.ID, said: Place)

    /// What the pointer is on, and what a card is up for.
    private var on: Told?, card: Told?
    /// The last two it was on: a card that comes up is of one of these.
    private var last: [Told] = []
    /// Where the pointer was last, and whether a card is up: the page then follows the pointer to it.
    private var point = CGPoint.zero, hasCard = false

    /// Another page, or none, that was told nothing.
    func forget() { (on, card, last, hasCard) = (nil, nil, [], false) }

    /// The page brought up the card of `key` of those it was told of, or put the last one away (nil).
    func heard(_ key: String?) {
        hasCard = key != nil
        card = last.last { $0.said.key == key }
    }

    func took(_ pointer: TranscriptPointer, _ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        guard side.isSolo else { return }
        switch pointer {
        case .moved(let point):
            self.point = point
            let now = side.view.surface.viewport.anchor(at: point).flatMap { Self.place($0, side.view, pane) }
            guard now?.id != on?.id || hasCard else { return }
            if let now, now.id != on?.id { last = Array(last.suffix(1)) + [now] }
            on = now
            say(side.view, pane)
        case .left(let point):
            guard on != nil || hasCard else { return }
            (on, self.point) = (nil, point)
            say(side.view, pane)
        case .pressed(let point):
            guard on != nil || hasCard else { return }
            self.point = point
            say(side.view, pane, down: true)
        case .scrolled:
            guard on != nil || hasCard else { return }
            putAway(pane)
        }
    }

    /// `side`'s view drew a frame in `pane`: a card goes where its link went, and a link that moved away from the pointer is left.
    func drew(_ side: AgentPaneMetalSide, _ pane: AgentPaneView) {
        guard on != nil || card != nil, side.isSolo else { return }
        let view = side.view, viewport = view.surface.viewport
        let held = on, shown = card
        let under: Told? = held.flatMap { held in viewport.anchor(at: point).flatMap { $0.id == held.id ? Self.place($0, view, pane) : nil } }
        let now: Told? = shown.flatMap { viewport.anchor($0.id) }.flatMap { Self.place($0, view, pane) }
        // Another in its place, or none.
        if let shown, now?.said.press != shown.said.press { return putAway(pane) }
        (on, card) = (under, now)
        if under?.said != held?.said || now?.said != shown?.said { say(view, pane, still: true) }
    }

    /// The reader scrolled, or what a card is up for is gone.
    private func putAway(_ pane: AgentPaneView) {
        (on, card) = (nil, nil)
        pane.evaluateScript(AgentPaneMetalPageRows.says(["hover": Pointer?.none]))
    }

    private func say(_ view: MetalTranscriptNSView, _ pane: AgentPaneView, down: Bool? = nil, still: Bool? = nil) {
        let at = AgentPaneMetalPageRows.onPage(CGRect(origin: point, size: .zero), of: view, in: pane)
        pane.evaluateScript(AgentPaneMetalPageRows.says(["hover": Pointer(x: at[0], y: at[1], down: down, still: still, on: on?.said, card: card?.said)]))
    }

    /// `anchor` as the page is told of it; nil for one it has no card for.
    private static func place(_ anchor: TranscriptAnchor, _ view: MetalTranscriptNSView, _ pane: AgentPaneView) -> Told? {
        let press: String, which: String
        switch anchor.id.on {
        case .words(let index): (press, which) = ("facts:\(index)", "w\(index)")
        case .control(let index): (press, which) = (AgentPaneMetalPageRows.AskedMenu(anchor.pointed).press ?? "", "c\(index)")
        case .link(let index): (press, which) = (AgentPaneMetalPageRows.AskedMenu(anchor.pointed).press ?? "", "l\(index)")
        }
        guard press == "sender" || ["link:", "session:", "facts:", "spot:", "pic:", "picture:"].contains(where: press.hasPrefix) else { return nil }
        let at = { (rect: CGRect) in AgentPaneMetalPageRows.onPage(rect, of: view, in: pane) }
        let said = Place(id: anchor.id.item, key: "\(anchor.id.item) \(anchor.id.block) \(which)", press: press, from: at(anchor.rect),
                         foot: at(CGRect(x: 0, y: anchor.foot, width: 0, height: 0))[1])
        return (anchor.id, said)
    }
}
#endif
