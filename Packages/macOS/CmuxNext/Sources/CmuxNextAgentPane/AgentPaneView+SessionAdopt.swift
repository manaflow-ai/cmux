public import AppKit
import CmuxNextCompat
import CmuxNextSettings
import CmuxNextWakeups

/// A prewarmed New Tab page opens an existing chat (a sidebar click, Open in Tab, a subagent's
/// pane): the page is loaded, mounted and connected to acpmux already, so it switches to the
/// chat in place (the switch `chat.select` makes, drawing a kept tail from `chat.tail.get` when
/// the host has one) instead of a new page loading, connecting and attaching cold.
///
/// It never shows its New Tab screen in the chat's pane, not for one frame. The page leaves that
/// screen in the event's own render (`acpmux-session-adopt`, newtab/adoption.ts), and until it
/// reports the chat drawn (`pane.painted`) the pane shows its cover (the loading state, or the
/// tab's saved frame from the last quit) with the page laid out outside the window: a Chromium
/// page draws in its own window over the pane, which no cover under it and no alpha hides.
extension AgentPaneView {
    /// How far outside the window a held page lies (as the New Tab spare's parking).
    static let awayOffset: CGFloat = -100_000

    static func awayFrame(of frame: NSRect) -> NSRect { frame.offsetBy(dx: awayOffset, dy: awayOffset) }

    /// Adopts this connected New Tab page for the tab of chat `session`; `tab` is that tab's key (where
    /// the reader left the chat is kept per tab, ``AgentPaneScrollAnchors``), and `revealTurn` is a turn
    /// its open asks to show (a subagent's pane: `subagent:<id>`). `moved` runs each time the held page
    /// changes place (out of the window now, back once it drew), so a Chromium page's window follows.
    /// `place`: where a released page of the chat left it (``AgentPaneWakeState/place``), over the tab's kept one.
    /// False when the page is no untouched, connected New Tab page (``AgentPaneModel/adoptSpareSession(_:)``).
    @discardableResult
    public func adoptSession(_ session: String, tab: String? = nil, revealTurn: String? = nil, place: AgentPaneScrollAnchor?? = nil,
                             moved: (@MainActor () -> Void)? = nil) -> Bool {
        guard model.adoptSpareSession(session) else { return false }
        // A spare adopted for a subagent's pane: the page built again after a crash or reload shows it too.
        model.shownSubagent = AgentPaneShownSubagent(reveal: revealTurn, session: session)
        holdPageAway(moved: moved)
        // A New Tab page drew without it (AgentTabStore.makeView); the chat's pane keeps it until it drew.
        // On before the loading state begins: that is where the chat-open trace binds and takes its
        // first sample, which would otherwise read the New Tab page's hidden cover as the chat's saved
        // frame and count the cover that follows in the same turn as a flash (cmux#32448).
        showsLoadingState = true
        beginLoadingState(openKind: .adopt)
        // The chat's surface (R55), not the New Tab page's; the loading state takes its color.
        applyTheme()
        // The chat's kept tail rides on the event: the page draws it in the event's own render,
        // where asking for it (`chat.tail.get`) cost a round trip a busy main thread lost to its
        // 250 ms race, leaving the pane empty until acpmux's attach answered. So does where the
        // reader left the chat: the page awaited `chat.scrollAnchor.get` (the same 250 ms race)
        // before its switch on every sidebar open.
        let json = Self.adoptEventDetail(session: session, revealTurn: revealTurn, tail: AgentPaneTailCache.shared.tail(for: session),
                                         place: place ?? Self.adoptedPlace(session: session, tab: tab))
        evaluateScript("window.dispatchEvent(new CustomEvent('acpmux-session-adopt', {detail: \(json)}))")
        return true
    }

    /// Adopts the chat another device binds to tab `tab` while this page has none (a phone's first
    /// send starts it there: `bind-conversation-tab-session` from no session), in place, as a
    /// sidebar open adopts a New Tab page; `adopted` gets it. `bound` reads the tab's session (nil:
    /// none yet, or the tree does not list the tab yet). The wait ends once the tab or this page has
    /// a chat, or the page is gone. A page with a draft is not adopted
    /// (``adoptSession(_:tab:revealTurn:moved:)``): its own send then says the tab has another chat.
    public func adoptWhenBound(_ bound: @escaping @MainActor @Sendable () -> String?, tab: String,
                               adopted: @escaping @MainActor (String) -> Void) {
        guard model.sessionId == nil else { return }
        // "": this page has its own chat, or is gone; nothing to adopt.
        let read: @MainActor @Sendable () -> String? = { [weak self] in
            guard let self, model.sessionId == nil else { return "" }
            return bound()
        }
        // task-owner: one wait per page with no chat; ends once its tab or the page has one, or the page is gone
        Task { [weak self] in
            for await value in ObservationStream(read) where value != nil {
                guard let self, let session = value, !session.isEmpty else { return }
                if adoptSession(session, tab: tab) { adopted(session) }
                return
            }
        }
    }

    /// Where the reader left chat `session` in tab `tab`, for its adopt event: `.some(nil)` when the
    /// store keeps no place (the chat opens at its latest message), nil when there is no store (a test
    /// host, the gallery: the page asks, and is answered nothing). One lookup in the store's bounded list.
    static func adoptedPlace(session: String, tab: String?) -> AgentPaneScrollAnchor?? {
        AgentPaneScrollAnchors.shared.map { $0.anchor(for: session, tab: tab) }
    }

    /// The adopt event's detail as JSON text (newtab/adoption.ts `sessionAdoption` reads it): the chat,
    /// the turn its open asks to show, the chat's tail the host keeps (``AgentPaneTailCache``), in
    /// the page's own shape, when it holds one, and `place`, where the reader left the chat in its tab:
    /// `.some(nil)` is none kept (sent as null: the chat opens at its latest message), `nil` that there
    /// is no place store (left out: the page asks `chat.scrollAnchor.get`, as before). Linear in the
    /// tail's size, which the cache bounds.
    nonisolated static func adoptEventDetail(session: String, revealTurn: String?, tail: JSONValue?,
                                             place: AgentPaneScrollAnchor?? = nil) -> String {
        var detail: [String: JSONValue] = ["sessionId": .string(session)]
        if let revealTurn { detail["revealTurn"] = .string(revealTurn) }
        if let tail { detail["tail"] = tail }
        if let place {
            detail["scrollAnchor"] = place.map { .object(["rowId": .string($0.rowId), "offset": .number($0.offset)]) } ?? .null
        }
        return JSONValue.object(detail).compactText
    }

    /// Tells the page the tab it now is (``AgentPaneModel/tabKey``, on each change), for a page a tab
    /// adopted after its handshake (a prewarmed spare): it keeps its Session Info by that tab from here
    /// (`acpmux-pane-tab`, sessionInfoState.ts). A page with no handshake yet gets it with its handshake.
    func announceTab() {
        guard model.hasHandshake, let tab = model.tabKey(),
              let data = try? JSONSerialization.data(withJSONObject: ["tab": tab], options: [.withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else { return }
        evaluateScript("window.dispatchEvent(new CustomEvent('acpmux-pane-tab', {detail: \(json)}))")
    }

    /// Lays the page outside the window now, before the pane shows this view, and back in place once
    /// it reports the chat drawn (or the loading state's give-up marks it painted). A Chromium page
    /// stays away for one more wait: its paint report can be the saved copy's, and Chromium had not
    /// drawn a frame in the page's own window yet, which drew nothing while out of sight; the pane
    /// showed blank there for 300 to 450 ms once the launch picture cleared (relaunch-shift frames
    /// bc10457b at 4a987b7e). So the page draws away (``PageWebView/afterFrame(at:_:)`` keeps it
    /// shown to Chromium) and comes back with its frame drawn, or after 3 s all the same.
    func holdPageAway(moved: (@MainActor () -> Void)?) {
        holdsPageAway = true
        pageContent.frame = Self.awayFrame(of: topBar.pageFrame(in: bounds))
        moved?()
        // Taken now, not at the paint: a picture whose paint waiter runs before this hold's (one set up
        // before the page showed in Chromium) waits all the same (frames b267b0e3: it cleared at the paint).
        let wait = paintedPageFrameWait ?? PaintedPageFrameWait()
        paintedPageFrameWait = wait
        model.whenPainted { [weak self, weak wait] in
            guard let self, let wait, paintedPageFrameWait === wait, !wait.started else { return }
            wait.started = true
            let back: @MainActor () -> Void = { [weak self, weak wait] in
                guard let self, let wait, paintedPageFrameWait === wait else { return }
                wait.deadline.cancel()
                paintedPageFrameWait = nil
                bringHeldPageBack(moved: moved, waiting: wait.waiters)
            }
            guard holdsPageAway, let page, page.showsChromium else { return back() }
            wait.deadline.schedule(after: .seconds(3)) { @MainActor in back() }
            // The page drew that frame parked away, detached and headless: the window has none of it. So it moves in
            // under the picture first, and the picture clears once the window shows its frame there (the window's
            // resize fence; frames d790eb02: white 450 to 680 ms when it cleared at the headless frame).
            page.afterFrame(at: restingFrame(of: topBar.pageFrame(in: bounds)).size) { [weak self, weak page] in
                guard let self, let page, paintedPageFrameWait === wait else { return }
                bringHeldPageBack(moved: moved, waiting: [])
                page.whenNextFrameShown { back() }
            }
        }
    }

    private func bringHeldPageBack(moved: (@MainActor () -> Void)?, waiting: [() -> Void]) {
        if holdsPageAway {
            holdsPageAway = false
            pageContent.frame = topBar.pageFrame(in: bounds)
            applyNativeRects() // the tab row's holes, taken while it was away, follow it back
            needsLayout = true
            moved?()
        }
        waiting.forEach { $0() }
    }

    /// Runs `body` once the page painted and, when it was held away for its frame, is back in place
    /// with it drawn (``holdPageAway(moved:)``): what a picture over the page waits for to clear.
    package func whenPageInPlace(_ body: @escaping () -> Void) {
        model.whenPainted { [weak self] in
            guard let self, let wait = paintedPageFrameWait else { return body() }
            wait.waiters.append(body)
        }
    }

    /// Whether a picture over the page may clear: the page painted and is not waiting away for its frame.
    package var pageInPlace: Bool { model.hasPainted && paintedPageFrameWait == nil }
}

/// A Chromium page held away until it painted, waiting there for its frame in its own window (``AgentPaneView/holdPageAway(moved:)``).
final class PaintedPageFrameWait {
    /// Brings the page back after 3 s when its frame never came.
    let deadline = DemandTimer(owner: "agentPane.paintedPage.frame")
    /// Run once the page is back in place (``AgentPaneView/whenPageInPlace(_:)``).
    var waiters: [() -> Void] = []
    /// The page painted: its frame wait began.
    var started = false
}
