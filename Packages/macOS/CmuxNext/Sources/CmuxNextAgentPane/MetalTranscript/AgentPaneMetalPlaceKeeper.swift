import Foundation
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscriptCore
import CmuxNextWakeups

/// Where the reader is, kept from the Metal transcript while it is the one they read (Metal only, where the page's own
/// transcript is hidden): written to ``AgentPaneScrollAnchors`` as the page writes its own, once a scroll settles and at
/// once when they leave or reach the latest message, and put in the wake state the app keeps at a quit or a release.
///
/// The hidden page never scrolls. Its place is the one it opened at, and it was the one kept: a chat read to its end, or
/// anywhere else, reopened there on every launch (verify on 5f1bf72: 6 of 6 at the same row, `bottom false`).
@MainActor
final class AgentPaneMetalPlaceKeeper {
    /// The page's own wait before a scroll counts as settled (`SCROLL_ANCHOR_SETTLE_MS`).
    static let settle: Duration = .milliseconds(400)

    private struct Seen: Equatable {
        var moves: Int
        var following: Bool
    }

    private let settled = DemandTimer(owner: "agent-pane.metal.keep-place")
    /// The reader's moves and following at the last frame since the chat's place was decided; nil before one.
    private var seen: Seen?
    /// The reader's moves when it was decided.
    private var opened = 0

    /// A frame the reader saw drew: their place is kept if it changed.
    func drew(_ side: AgentPaneMetalSide) {
        guard side.placeHow != nil else { return }
        let viewport = side.view.surface.viewport
        let now = Seen(moves: viewport.readerMoves, following: viewport.followsBottom)
        guard now != seen else { return }
        if seen == nil {
            opened = now.moves
            AgentPaneScrollAnchors.shared?.metalSides.add(side)
        }
        // Leaving or reaching the latest message is kept at once, by the heights there are: laying out what is above the
        // view waits for the scroll to settle.
        let turned = now.following != seen?.following
        seen = now
        if turned { keep(side, estimated: true) }
        settled.schedule(after: Self.settle) { @MainActor [weak self, weak side] in
            if let self, let side { self.keep(side) }
        }
    }

    /// The side is about to hold another chat: the one it holds keeps its place now.
    func leave(_ side: AgentPaneMetalSide) {
        keep(side)
        settled.cancel()
        seen = nil
    }

    private func keep(_ side: AgentPaneMetalSide, estimated: Bool = false) {
        guard let session = side.seeded, let place = place(side, estimated: estimated) else { return }
        AgentPaneScrollAnchors.shared?.remember(place, for: session, tab: side.pane?.model.tabKey())
    }

    /// The reader's place on `side`, `.some(nil)` at the latest message; nil while it is the page's to say (side by side),
    /// not decided yet, or the bottom only because the kept row never came and the reader has not moved since: the kept
    /// place stands.
    private func place(_ side: AgentPaneMetalSide, estimated: Bool = false) -> AgentPaneScrollAnchor?? {
        guard Self.reads(side), side.placeHow != nil, seen != nil else { return nil }
        let viewport = side.view.surface.viewport
        if side.placeHow == "bottom", viewport.readerMoves == opened { return nil }
        if viewport.followsBottom { return .some(nil) }
        return AgentPaneMetalPlace.anchor(in: viewport, rows: side.rows.drawnRows, estimated: estimated).map { .some($0) }
    }

    /// Whether the reader reads `side`'s Metal transcript and not the page's.
    private static func reads(_ side: AgentPaneMetalSide) -> Bool {
        side.on && side.pane.map(AgentPaneMetalSolo.hidesTranscript) == true
    }

    /// Whether chat `session`'s place in tab `tab` is `side`'s to keep, so its page's report is not the reader's.
    static func keeps(_ side: AgentPaneMetalSide, _ session: String, tab: String?) -> Bool {
        side.seeded == session && side.pane?.model.tabKey() == tab && reads(side)
    }

    /// The reader's place in `pane`, `.some(nil)` at the latest message; nil when the page's stands.
    static func place(in pane: AgentPaneView) -> AgentPaneScrollAnchor?? {
        guard let side = AgentPaneMetalSide.side(of: pane, create: false) else { return nil }
        return side.keeper.place(side)
    }
}
#endif

extension AgentPaneScrollAnchors {
    /// A page's report of where chat `sessionId` rests in tab `tab` (``remember(_:for:tab:)``), unless its transcript is
    /// hidden under a Metal one the reader scrolls instead (DEBUG, Metal only).
    func pageReported(_ anchor: AgentPaneScrollAnchor?, for sessionId: String, tab: String?) {
        #if DEBUG || CMUX_BENCH_HOOKS
        if metalSides.allObjects.contains(where: { AgentPaneMetalPlaceKeeper.keeps($0, sessionId, tab: tab) }) { return }
        #endif
        remember(anchor, for: sessionId, tab: tab)
    }
}

extension AgentPaneView {
    /// What the page says it holds, with the reader's place from the Metal transcript when that is the one they read
    /// (DEBUG, Metal only).
    func metalPlaced(_ wake: AgentPaneWakeState) -> AgentPaneWakeState {
        #if DEBUG || CMUX_BENCH_HOOKS
        guard let place = AgentPaneMetalPlaceKeeper.place(in: self) else { return wake }
        var wake = wake
        wake.scrollAnchor = place
        wake.atLatest = place == nil ? true : nil
        return wake
        #else
        return wake
        #endif
    }
}
