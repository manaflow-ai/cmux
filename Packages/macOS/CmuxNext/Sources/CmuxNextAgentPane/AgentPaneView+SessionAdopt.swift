import AppKit
import CmuxNextCompat
import CmuxNextSettings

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
    /// False when the page is no untouched, connected New Tab page (``AgentPaneModel/adoptSpareSession(_:seed:)``).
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
        let subagentTone = model.shownSubagent.flatMap { SubagentTabTitles.shared.tone(of: $0.subagent, of: $0.session) }
        let json = Self.adoptEventDetail(session: session, revealTurn: revealTurn, tail: AgentPaneTailCache.shared.tail(for: session),
                                         place: place ?? Self.adoptedPlace(session: session, tab: tab), subagentTone: subagentTone)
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
                                             place: AgentPaneScrollAnchor?? = nil, subagentTone: Int? = nil) -> String {
        var detail: [String: JSONValue] = ["sessionId": .string(session)]
        if let revealTurn { detail["revealTurn"] = .string(revealTurn) }
        if let subagentTone, (0..<5).contains(subagentTone) { detail["subagentTone"] = .number(Double(subagentTone)) }
        if let tail { detail["tail"] = tail }
        if let place {
            detail["scrollAnchor"] = place.map { .object($0.pageObject) } ?? .null
        }
        return JSONValue.object(detail).compactText
    }

    /// Tells the page the tab it now is (``AgentPaneModel/tabKey``, on each change), for a page a tab
    /// adopted after its handshake (a prewarmed spare): it keeps its Session Info by that tab from here
    /// (`acpmux-pane-tab`, sessionInfoState.ts). A page with no handshake yet gets it with its handshake.
    func announceTab() {
        guard model.hasHandshake, let tab = model.tabKey() else { return }
        evaluateScript(paneTabAnnouncementScript(tab))
    }

    /// Lays the page outside the window now, before the pane shows this view, and back in place in
    /// the turn it reports the chat drawn (or the loading state's give-up marks it painted).
    func holdPageAway(moved: (@MainActor () -> Void)?, bootReveals: Bool = false, beforeReveal: (@MainActor () -> Void)? = nil) {
        if let beforeReveal { ground.beforeHeldPageReveal = beforeReveal }
        holdsPageAway = true
        pageContent.frame = Self.awayFrame(of: topBar.pageFrame(in: bounds))
        moved?()
        (bootReveals ? model.whenBootShowsOrPainted : model.whenPainted) { [weak self] in
            guard let self, holdsPageAway else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let before = ground.beforeHeldPageReveal
            ground.beforeHeldPageReveal = nil
            before?()
            pageContent.frame = topBar.pageFrame(in: bounds) // back on-screen BEFORE clearing holdsPageAway so didSet syncs Chromium visible
            holdsPageAway = false
            applyNativeRects() // the tab row's holes, taken while it was away, follow it back
            needsLayout = true
            moved?()
            CATransaction.commit()
        }
    }
}

extension AgentPaneScrollAnchor {
    /// The place as the page reads it (`chat.scrollAnchor.get`, the adopt event): `seq` only when kept.
    nonisolated var pageObject: [String: JSONValue] {
        var object: [String: JSONValue] = ["rowId": .string(rowId), "offset": .number(offset)]
        if let seq { object["seq"] = .number(Double(seq)) }
        return object
    }
}

private nonisolated let paneTabAnnouncementPrefix = Array(
    #"window.dispatchEvent(new CustomEvent('acpmux-pane-tab', {detail: {"tab":"#.utf8
)
private nonisolated let paneTabAnnouncementSuffix = Array("}}))".utf8)

private nonisolated func paneTabAnnouncementScript(_ tab: String) -> String {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(paneTabAnnouncementPrefix.count + tab.utf8.count + paneTabAnnouncementSuffix.count + 2)
    bytes.append(contentsOf: paneTabAnnouncementPrefix)
    JSONCoders.appendJSONString(tab, to: &bytes, escapeLineSeparators: true)
    bytes.append(contentsOf: paneTabAnnouncementSuffix)
    return String(decoding: bytes, as: UTF8.self)
}
