public import CmuxNextSettings
import CmuxNextWakeups
import Foundation
import WebKit

/// How a pooled document took its last claim (`debug.page`, `debug.page_host_pool`).
public struct PageClaimOutcome: Sendable, Equatable {
    public enum Path: String, Sendable {
        /// The parked document acknowledged the claim and kept running (no navigation).
        case acknowledged
        /// The document answered that it was not parked (it already ran): reloaded at once.
        case refused
        /// No answer to any send of the claim (``PageWebView/claimResendDelays``): reloaded.
        case timedOut
        /// Another page origin, or a document that had not loaded: a plain load.
        case loaded
    }

    public var path: Path
    /// From the claim to the acknowledgement or the fallback reload.
    public var milliseconds: Double
}

/// The pending claim of a pooled host's document (one at a time; a newer claim, a new document or
/// close ends it).
@MainActor
final class PageClaimState {
    var generation: UInt64 = 0
    var pending = false
    var start = ContinuousClock.now
    var outcome: PageClaimOutcome?
    /// Deadlines passed for the pending claim (``PageWebView/claimResendDelays``).
    var attempt = 0
    /// The fallback deadline's clock (tests inject a manual one).
    var clock: any Clock<Duration> = ContinuousClock() {
        didSet { deadline = DemandTimer(owner: "PageWebView.claim", clock: clock) }
    }
    private(set) var deadline = DemandTimer(owner: "PageWebView.claim")
    var budget: Duration = PageWebView.claimAcknowledgementBudget
    /// Tests answer the claim themselves (nil: the document answers through the router).
    var call: (@MainActor (JSONValue) async throws -> JSONValue)?
    /// Tests count the fallback reloads (nil: the document reloads).
    var reloadOverride: (@MainActor () -> Void)?

    /// Ends the pending claim; true when it was pending.
    func end() -> Bool {
        generation &+= 1
        deadline.cancel()
        defer { pending = false }
        return pending
    }
}

/// What a claim sent to the document came back with.
enum PageClaimAnswer: Equatable {
    /// `{claimed: true}`.
    case claimed
    /// `cmux.page.not_parked` to a claim sent again: an earlier send reached the document and its reply
    /// was lost (the transport dropped it), so the document already shows the claim.
    case claimedEarlier
    /// The document answered that it already ran (`{claimed: false}`, or `not_parked` to the first send).
    case refused
    /// No answer: the router reset or closed, or the page host's sender failed (a transport reconnect).
    case failed
}

/// Claiming the parked spare's document without a reload (cx-5vg7).
///
/// A pooled host loads its document parked: a document-start script sets `__cmuxPageParked`, and
/// the shared page client (webviews/src/pages/shared/pageClient.ts) holds every call and
/// subscription, so the spare never reads through its empty router and never shows a failed read.
/// A claim of the same page binds the claim's routes, then calls `cmux.page.claim {route}` on the
/// document: the client shows the route, sends what it held and acknowledges. Only when the
/// document refuses (it already ran: a released host parked again), or stays silent through every
/// send of the claim (``claimResendDelays``), does the host reload it, under a picture of itself.
///
/// A live document that does not answer in time is not reloaded under the person. Leo's NIGHTLY,
/// 2026-11-30 02:18:57Z: a transport reconnect dropped the page host's sends ("Cannot find context"), the
/// claim of a new tab went unanswered for 250 ms, and the host reloaded the visible page with no cover;
/// three more new tabs reloaded the same way within 30 min (Leo: "every now and then the entire chat
/// re-renders... we can't be having these weird intermittent refreshes").
extension PageWebView {
    /// The fallback deadline for the claim acknowledgement: 250 ms. The acknowledgement is one script
    /// evaluation and one reply, but on the first open after launch the parked document answered 45-88 ms
    /// after its claim on a fleet Mac (bench-settings-open.py, 2026-11-15), and the 50 ms budget then
    /// reloaded a live document in 3 of 5 first opens: the page showed at about 285 ms instead of 176 ms.
    /// A false reload costs 100-500 ms; a document that really is silent (none was seen) now waits 250 ms
    /// before its reload, and one that already ran answers `refused` at once.
    public static let claimAcknowledgementBudget: Duration = .milliseconds(250)

    static let claimOp = "cmux.page.claim"
    static let parkedScript = "globalThis.__cmuxPageParked = true;"

    /// Whether the current document still holds the parked flag (``parkedScript``), nil when it cannot say. The
    /// flag is the host's own document-start script, not the bundle's content: a test asks the host here, so no
    /// suite runs page JavaScript on a built bundle.
    func documentIsParked() async -> Bool? {
        try? await webKitView.callAsyncJavaScript("return globalThis.__cmuxPageParked === true;",
                                                  arguments: [:], in: nil, contentWorld: .page) as? Bool
    }

    /// How the last claim of this host went; nil before the first claim.
    public var lastClaim: PageClaimOutcome? { claimState.outcome }

    /// Hands the claim to the current document (``retarget(descriptor:routes:route:documentAttributes:surface:dynamicResources:)``
    /// already bound the routes) and reloads it only when it does not acknowledge.
    func claimDocument(documentAttributes: [String: String]) {
        // Its parked frame was the window's whole content: shown at once in a narrower pane, it
        // drew its wide layout, then blank tiles while it laid out again. The pane keeps what it
        // showed until the page drew at the pane's size (PanePaintHold).
        paintedUptime = nil
        repaintsAtNextLayout = true
        needsLayout = true
        _ = claimState.end()
        let state = claimState
        let generation = state.generation
        state.pending = true
        state.start = .now
        if let script = Self.attributesScript(documentAttributes) { webView.evaluateJavaScript(script, completionHandler: nil) }
        applyTheme(force: true)
        applyLanguage()
        applyLiveDocumentAttributes()
        let params: JSONValue = route.map { ["route": .string($0)] } ?? .object([:])
        state.attempt = 0
        sendClaim(generation, params, resent: false)
        state.deadline.schedule(after: state.budget) { @MainActor [weak self] in
            self?.claimUnanswered(generation, params)
        }
    }

    /// The waits after ``claimAcknowledgementBudget`` before the claim is sent again: the document is
    /// asked at 250 ms, 1 s, 2 s and 4 s, and reloaded only when nothing answered by 8 s.
    static let claimResendDelays: [Duration] = [.milliseconds(750), .seconds(1), .seconds(2), .seconds(4)]
    static let notParkedCode = "cmux.page.not_parked"

    private func sendClaim(_ generation: UInt64, _ params: JSONValue, resent: Bool) {
        let router = router
        let call = claimState.call ?? { params in try await router.callPage(Self.claimOp, params: params) }
        // task-owner: one send of the claim; it ends with the document's answer or the router's reset.
        Task { @MainActor [weak self] in
            let answer: PageClaimAnswer
            do {
                let reply = try await call(params)
                answer = reply["claimed"]?.boolValue == true ? .claimed : .refused
            } catch let error as PageError where error.code == Self.notParkedCode {
                answer = resent ? .claimedEarlier : .refused
            } catch {
                answer = .failed
            }
            self?.claimAnswered(generation, answer, route: params["route"]?.stringValue)
        }
    }

    private func claimAnswered(_ generation: UInt64, _ answer: PageClaimAnswer, route: String?) {
        guard claimState.generation == generation, claimState.pending else { return }
        switch answer {
        case .claimed:
            finishClaim(.acknowledged)
        case .claimedEarlier:
            // The lost reply's claim showed the route; a document that ran before it is moved to the route here.
            if let route { webView.evaluateJavaScript("if (location.hash !== \(JSONValue.string(route).compactText)) location.replace(\(JSONValue.string(route).compactText));", completionHandler: nil) }
            finishClaim(.acknowledged)
        case .refused:
            finishClaim(.refused)
        case .failed:
            // A document that ended or navigated meanwhile is loading again on its own: nothing to reload.
            if !loaded { finishClaim(.timedOut) }
            // A live one is asked again at the next deadline (``claimUnanswered(_:_:)``).
        }
    }

    private func claimUnanswered(_ generation: UInt64, _ params: JSONValue) {
        let state = claimState
        guard state.generation == generation, state.pending else { return }
        guard loaded else { return finishClaim(.timedOut) }
        state.attempt += 1
        guard state.attempt <= Self.claimResendDelays.count else { return finishClaim(.timedOut) }
        logger.notice("page \(self.descriptor.id, privacy: .public) claim unanswered after \(state.attempt) deadline(s); sending it again")
        sendClaim(generation, params, resent: true)
        state.deadline.schedule(after: Self.claimResendDelays[state.attempt - 1]) { @MainActor [weak self] in
            self?.claimUnanswered(generation, params)
        }
    }

    /// Records a claim that loaded its document.
    func noteLoadedClaim() {
        _ = claimState.end()
        // The loaded document reports its own first paint, not the one it replaces.
        repaintsAtNextLayout = false
        claimState.outcome = PageClaimOutcome(path: .loaded, milliseconds: 0)
    }

    private func finishClaim(_ path: PageClaimOutcome.Path) {
        let state = claimState
        guard state.end() else { return }
        let (seconds, attoseconds) = (ContinuousClock.now - state.start).components
        state.outcome = PageClaimOutcome(path: path,
                                         milliseconds: Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
        guard path != .acknowledged else {
            if repaintsAtNextLayout { needsLayout = true }
            resumeLoadWaiters()
            return
        }
        // A document that ended or navigated during the claim loads again on its own (the crash path's reload).
        guard loaded else { return }
        // The reloaded document reports its own first paint.
        repaintsAtNextLayout = false
        logger.notice("page \(self.descriptor.id, privacy: .public) claim \(path.rawValue, privacy: .public) after \(Int(state.outcome?.milliseconds ?? 0)) ms; reloading (cause claim, covered \(self.isShownForHealth))")
        if let reloadOverride = state.reloadOverride { return reloadOverride() }
        guard isShownForHealth else {
            loaded = false
            return reloadDocument()
        }
        // In sight: the route goes into the URL first, then the document reloads under a picture of itself.
        let fragment = route ?? "/"
        // retry-prompt-ok: page script setting its own URL before a covered reload, not text a person reads
        webView.evaluateJavaScript("history.replaceState(null, \"\", \(JSONValue.string(fragment).compactText));") { [weak self] _, _ in
            guard let self, !self.isClosed else { return }
            WebDevOverrideWatcher.shared.pageReload.reloadUnderCover(self)
        }
    }

    /// Loads the current page URL again (a plain load of the same URL with another fragment is only
    /// a fragment navigation in WebKit, so this reloads from script).
    func reloadDocument() {
        let fragment = route ?? "/"
        // retry-prompt-ok: page script reloading its own document after a claim, not text a person reads
        webView.evaluateJavaScript("history.replaceState(null, \"\", \(JSONValue.string(fragment).compactText)); location.reload();",
                                   completionHandler: nil)
    }
}
