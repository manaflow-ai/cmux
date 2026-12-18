import Foundation

/// A prewarmed New Tab page opens a new chat that has a seed (New Agent Chat's folder, a draft another tab handed
/// over, a prompt): the page is loaded, mounted and connected to acpmux already, so it becomes that chat in place
/// instead of a new page loading, answering its handshake and connecting cold (about 570 ms to the chat's first
/// frame at 30 workspaces, 2026-12-07; an adopted page draws in the frames after the key).
///
/// A chat gets its seed with its page's handshake, and the spare's handshake is past. So the seed follows it: the
/// model takes the seed in the open's turn (``AgentPaneModel/adoptSpareSession(_:seed:)``), and the page gets what
/// the chat's own `ready` reply would have carried (``AgentPaneHandshakeReply/seedAdoption(in:)``: the seed handed
/// out once, the store's start folder, the folder's GitHub repository) in one `acpmux-seed-adopt` event
/// (webviews newtab/seedAdoption.ts), which it applies as it applies a handshake.
///
/// What the pane shows is what a new chat's own page shows: its loading state until the page reports the chat
/// drawn (`pane.painted`), with the page laid out outside the window meanwhile, as a spare that adopts an existing
/// chat is (``AgentPaneView/adoptSession(_:tab:revealTurn:place:moved:)``). The New Tab screen never shows in the
/// chat's pane: a paint report of that screen (one that comes before the seed was handed, or that says New Tab) is
/// no chat's (``AgentPaneSeedAdoptionPaint``).
///
/// ```swift
/// if AgentPaneSeedAdopter(spare).adopt(seed, moved: pagesMoved) { views[tab] = spare }
/// ```
@MainActor
public struct AgentPaneSeedAdopter {
    public static let event = "acpmux-seed-adopt"

    let view: AgentPaneView

    public init(_ view: AgentPaneView) {
        self.view = view
    }

    /// Adopts the connected New Tab page for a new chat with `seed`. `moved` runs each time the held page changes
    /// place (out of the window now, back once it drew), so a Chromium page's window follows. False, changing
    /// nothing, when the seed needs a handshake of its own (``AgentPaneSeedSource/handsAfterHandshake``) or the page
    /// is no untouched, connected New Tab page.
    @discardableResult
    public func adopt(_ seed: AgentPaneSeedSource, moved: (@MainActor () -> Void)? = nil) -> Bool {
        let model = view.model
        guard seed.handsAfterHandshake, model.adoptSpareSession(nil, seed: seed) else { return false }
        view.holdPageAway(moved: moved)
        // As an adopted existing chat: the chat's pane keeps its loading state until the page drew the chat.
        view.showsLoadingState = true
        view.beginLoadingState(openKind: .adopt)
        view.applyTheme()
        // The store's start folder is asked for now, beside the seed's own read, as a handshake asks for it.
        model.startFolders.prefetch(for: model)
        // task-owner: one hand-over per adoption; it ends once the page was told, or it closed or became another chat
        Task { [view] in
            let handshake = await AgentPaneHandshakeReply.seedAdoption(in: model)
            guard model.seedAdoptionPaint.phase == .pending else { return } // it became another chat or page meanwhile
            guard !model.pageClosed, model.sessionId == nil, model.newTab == nil, let detail = Self.eventDetail(handshake) else {
                model.seedAdoptionPaint.phase = .none
                return
            }
            model.seedAdoptionPaint.phase = .handed
            view.evaluateScript("window.dispatchEvent(new CustomEvent('\(Self.event)', {detail: \(detail)}))")
        }
        return true
    }

    /// The adopt event's detail as JSON text: the handshake's coded fields (the page reads them by the names its
    /// handshake has), never its connection.
    nonisolated static func eventDetail(_ handshake: AgentPaneHandshake) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(handshake)).flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// Which of an adopted page's paint reports (`pane.painted`) are still its New Tab screen's. From the adoption until
/// the seed was handed to the page every report is: the page has not been told it is a chat. After that a report that
/// says New Tab (the page sends `newTabDrawn` only while it shows that screen) was on its way when the event went:
/// the first report without it is the chat's, and ends the watch. An existing chat's adoption has the same watch from
/// its start: its event goes in the adoption's own turn, so a report that says New Tab is never that chat's first paint.
nonisolated struct AgentPaneSeedAdoptionPaint: Sendable, Equatable {
    enum Phase: Sendable {
        case none, pending, handed

        /// Where the watch starts when a page is adopted: a new chat's seed (`session` nil) is still to be handed;
        /// an existing chat's page was told already (``AgentPaneView/adoptSession(_:tab:revealTurn:place:moved:)``).
        static func atAdoption(ofSession session: String?) -> Phase { session == nil ? .pending : .handed }
    }

    var phase = Phase.none

    /// Whether the report is the New Tab screen's (it marks nothing painted). `newTabDrawn`: the report's own field.
    mutating func ignores(newTabDrawn: Bool?) -> Bool {
        switch phase {
        case .none: return false
        case .pending: return true
        case .handed:
            if newTabDrawn != nil { return true }
            phase = .none
            return false
        }
    }
}

/// Which new chat's tab adopts the prewarmed, connected New Tab page with its seed (CmuxNextApp's
/// `AgentTabStore.view(for:)`; ``AgentPaneSeedAdopter``): a chat of this Mac's acpmux that has no session yet and is
/// no New Tab page, whose seed a loaded page can take, with no kept or relaunch wake state (a composer its own
/// handshake hands over) and no turn its open asks to show.
public nonisolated struct AgentPaneSeedSpareAdoption: Sendable, Equatable {
    public var thisMac: Bool
    public var session: String?
    public var newTabPage: Bool
    /// ``AgentPaneSeedSource/handsAfterHandshake`` of the tab's seed; false with no seed.
    public var seedHandsAfterHandshake: Bool
    public var wake: Bool
    public var revealsTurn: Bool

    public init(thisMac: Bool, session: String?, newTabPage: Bool, seedHandsAfterHandshake: Bool, wake: Bool, revealsTurn: Bool) {
        (self.thisMac, self.session, self.newTabPage) = (thisMac, session, newTabPage)
        (self.seedHandsAfterHandshake, self.wake, self.revealsTurn) = (seedHandsAfterHandshake, wake, revealsTurn)
    }

    public var adopts: Bool {
        thisMac && (session ?? "").isEmpty && !newTabPage && seedHandsAfterHandshake && !wake && !revealsTurn
    }
}
