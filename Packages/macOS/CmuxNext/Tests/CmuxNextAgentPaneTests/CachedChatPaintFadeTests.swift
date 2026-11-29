import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The pane's loading state fades its background out over the page in ``MotionFade/fadeIn`` (120 ms)
/// when a chat's page first paints, which Leo asked for on 2026-10-14 for a chat the app had not
/// loaded. A chat the page drew from a kept tail (tailCache.ts, ``AgentPaneTailCache``) is already
/// on screen in that first frame, so that fade puts 120 ms of softness on the one open that is
/// instant — "instant if cached" (Leo 2026-10-20). The page says which of the two it drew in its
/// paint report; these hold the host to acting on it.
@Suite(.serialized)
@MainActor
struct CachedChatPaintFadeTests {
    /// No daemon: nothing here gets as far as a handshake.
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func aPaintReportCarriesWhetherThePageDrewAKeptTail() {
        let cached = AgentPaneRequest(body: ["method": "pane.painted", "params": ["drewKeptTail": true]])
<<<<<<< ours
        guard case .painted(let fromKeptTail, _, _, _, _) = cached else { return #expect(Bool(false), "pane.painted did not parse") }
=======
        guard case .painted(let fromKeptTail, _, _, _) = cached else { return #expect(Bool(false), "pane.painted did not parse") }
>>>>>>> theirs
        #expect(fromKeptTail, "the page said it drew a kept tail and the host did not keep that")
    }

    /// An older page, and the host's own give-up path, say nothing: a chat read for the first time
    /// is what the fade was made for, so the absent fact has to mean cold.
    @Test func aPaintReportWithoutTheFactMeansTheChatWasReadCold() {
        let bare = AgentPaneRequest(body: ["method": "pane.painted", "params": [:]])
<<<<<<< ours
        guard case .painted(let fromKeptTail, let settled, let copy, _, _) = bare else { return #expect(Bool(false), "pane.painted did not parse") }
=======
        guard case .painted(let fromKeptTail, let settled, let copy, _) = bare else { return #expect(Bool(false), "pane.painted did not parse") }
>>>>>>> theirs
        #expect(!fromKeptTail)
        #expect(!settled, "a report that did not say settled was read as the settled view")
        #expect(!copy, "a report that did not say copy was read as the saved copy")
        let noParams = AgentPaneRequest(body: ["method": "pane.painted"])
<<<<<<< ours
        guard case .painted(let withoutParams, let settledWithoutParams, _, _, _) = noParams else { return #expect(Bool(false), "pane.painted did not parse") }
=======
        guard case .painted(let withoutParams, let settledWithoutParams, _, _) = noParams else { return #expect(Bool(false), "pane.painted did not parse") }
>>>>>>> theirs
        #expect(!withoutParams)
        #expect(!settledWithoutParams)
    }

    /// hq#9655 stage 1: the page says its first frame was the chat's settled view; a value that is
    /// not a Bool (a malformed or future page) reads as absent, never as settled.
    @Test func aPaintReportCarriesWhetherItWasTheSettledView() {
        let settled = AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": true]])
<<<<<<< ours
        guard case .painted(let fromKeptTail, let isSettled, _, _, _) = settled else { return #expect(Bool(false), "pane.painted did not parse") }
=======
        guard case .painted(let fromKeptTail, let isSettled, _, _) = settled else { return #expect(Bool(false), "pane.painted did not parse") }
>>>>>>> theirs
        #expect(isSettled, "the page said it drew the settled view and the host did not keep that")
        #expect(!fromKeptTail)
        let odd = AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": "yes"]])
<<<<<<< ours
        guard case .painted(_, let oddSettled, _, _, _) = odd else { return #expect(Bool(false), "pane.painted did not parse") }
=======
        guard case .painted(_, let oddSettled, _, _) = odd else { return #expect(Bool(false), "pane.painted did not parse") }
>>>>>>> theirs
        #expect(!oddSettled)
    }

<<<<<<< ours
    /// The saved copy's report (chatSnapshot/live.ts) says `copy`: the relaunch bench's live-paint mark
    /// (`agent_pane.page_painted`) waits for the page's own paint, not the inert copy.
    @Test func aPaintReportCarriesWhetherItWasTheSavedCopy() {
        let copy = AgentPaneRequest(body: ["method": "pane.painted", "params": ["drewKeptTail": true, "copy": true]])
        guard case .painted(let fromKeptTail, _, let isCopy, _, _) = copy else { return #expect(Bool(false), "pane.painted did not parse") }
        #expect(isCopy, "the page said it drew the saved copy and the host did not keep that")
        #expect(fromKeptTail)
        let odd = AgentPaneRequest(body: ["method": "pane.painted", "params": ["copy": "yes"]])
        guard case .painted(_, _, let oddCopy, _, _) = odd else { return #expect(Bool(false), "pane.painted did not parse") }
        #expect(!oddCopy)
    }

    /// A chat's first open has no settled view (acpmux writes it for the next open): the page says `live`
    /// once its attach to the chat answered, which is what a remote chat's `agent.chat.live_paint` keys on.
    @Test func aPaintReportCarriesWhetherTheChatOnScreenIsLive() {
        let live = AgentPaneRequest(body: ["method": "pane.painted", "params": ["live": true]])
        guard case .painted(_, let isSettled, let isCopy, let isLive, _) = live else { return #expect(Bool(false), "pane.painted did not parse") }
        #expect(isLive, "the page said the chat on screen is live and the host did not keep that")
        #expect(!isSettled && !isCopy)
        let odd = AgentPaneRequest(body: ["method": "pane.painted", "params": ["live": "yes"]])
        guard case .painted(_, _, _, let oddLive, _) = odd else { return #expect(Bool(false), "pane.painted did not parse") }
        #expect(!oddLive)
    }

=======
    /// The saved copy's report (chatSnapshot/live.ts) says `copy`: the relaunch bench's live-paint mark
    /// (`agent_pane.page_painted`) waits for the page's own paint, not the inert copy.
    @Test func aPaintReportCarriesWhetherItWasTheSavedCopy() {
        let copy = AgentPaneRequest(body: ["method": "pane.painted", "params": ["drewKeptTail": true, "copy": true]])
        guard case .painted(let fromKeptTail, _, let isCopy, _) = copy else { return #expect(Bool(false), "pane.painted did not parse") }
        #expect(isCopy, "the page said it drew the saved copy and the host did not keep that")
        #expect(fromKeptTail)
        let odd = AgentPaneRequest(body: ["method": "pane.painted", "params": ["copy": "yes"]])
        guard case .painted(_, _, let oddCopy, _) = odd else { return #expect(Bool(false), "pane.painted did not parse") }
        #expect(!oddCopy)
    }

    /// A chat's first open has no settled view (acpmux writes it for the next open): the page says `live`
    /// once its attach to the chat answered, which is what a remote chat's `agent.chat.live_paint` keys on.
    @Test func aPaintReportCarriesWhetherTheChatOnScreenIsLive() {
        let live = AgentPaneRequest(body: ["method": "pane.painted", "params": ["live": true]])
        guard case .painted(_, let isSettled, let isCopy, let isLive) = live else { return #expect(Bool(false), "pane.painted did not parse") }
        #expect(isLive, "the page said the chat on screen is live and the host did not keep that")
        #expect(!isSettled && !isCopy)
        let odd = AgentPaneRequest(body: ["method": "pane.painted", "params": ["live": "yes"]])
        guard case .painted(_, _, _, let oddLive) = odd else { return #expect(Bool(false), "pane.painted did not parse") }
        #expect(!oddLive)
    }

>>>>>>> theirs
    @Test func theModelKeepsWhatTheFirstPaintSaidItDrew() async {
        let cached = AgentPaneModel(host: NoHost())
        _ = await cached.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["drewKeptTail": true]]))
        #expect(cached.hasPainted)
        #expect(cached.paintedFromKeptTail)
        let cold = AgentPaneModel(host: NoHost())
        _ = await cold.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        #expect(cold.hasPainted)
        #expect(!cold.paintedFromKeptTail)
        #expect(!cold.paintedSettled)
        let settled = AgentPaneModel(host: NoHost())
        _ = await settled.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": true]]))
        #expect(settled.hasPainted)
        #expect(settled.paintedSettled)
        // Only the first report describes the frame the hold ended on.
        _ = await cold.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": true]]))
        #expect(!cold.paintedSettled, "a later report rewrote what the first frame was")
    }

    /// The decision itself: a cached chat shows in one frame, a cold chat fades, and the two cases
    /// that never faded (a New Tab page, a page a pane holds hidden for its swap) still do not.
    @Test func onlyAChatReadColdFadesIn() {
        #expect(!AgentPaneView.pageFades(hasNewTab: false, isVisible: true, fromKeptTail: true),
                "a chat drawn from a kept tail is already on screen; fading it in is 120 ms of softness on an instant open")
        #expect(AgentPaneView.pageFades(hasNewTab: false, isVisible: true, fromKeptTail: false))
        #expect(!AgentPaneView.pageFades(hasNewTab: true, isVisible: true, fromKeptTail: false))
        #expect(!AgentPaneView.pageFades(hasNewTab: false, isVisible: false, fromKeptTail: false))
        #expect(!AgentPaneView.pageFades(hasNewTab: false, isVisible: true, fromKeptTail: false, settled: true),
                "the settled view is the chat as it stands; the hold ends on it in one step")
    }
}
