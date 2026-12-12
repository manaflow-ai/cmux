public import CmuxNextSettings
public import Foundation

/// A started chat as a new chat split from it starts (Austin, 2026-12-02: "cmd D and cmd shift D should
/// inherit the settings from the gui that is currently selected where cmd N does the last one that was
/// used"): its agent, model and, for a Cloud chat, its level, and where it runs. Split Right and Split Down
/// from a chat open the New Tab page in the split (NewTabPage.split) with this as the page's start
/// (``AgentPaneNewTab/startAs``); Cmd-N and Cmd-T keep the remembered last pick (``AgentPaneLastPicks``).
///
/// The chat's page sends it (`chat.startPick`, webviews chatStartPick.ts) whenever it changes; it is
/// never written to the remembered picks, and the new page only draws it on its chips: the person's Send
/// starts the chat, so nothing is applied without their gesture (#72469 reverted carrying settings into
/// a chat's start with no click behind them).
public nonisolated struct AgentChatStartPick: Codable, Sendable, Equatable {
    /// Where the chat runs, as the new chat's Where picks it.
    public enum Place: String, Codable, Sendable {
        /// This Mac (or, for a page on another machine, that machine: the page starts there anyway).
        case local
        /// A Cloud machine: the new page picks Cloud, as New Cloud Chat does.
        case cloud
        /// Another machine acpmux lists (``peer``).
        case machine
    }

    public var harness: String?
    public var model: String?
    /// A Cloud chat's level: a Cloud start sends it with its pick. This Mac's level is not carried (its
    /// change is a session option, which needs a click).
    public var effort: String?
    public var place: Place?
    /// The machine of a ``Place/machine`` chat.
    public var peer: String?

    public init(harness: String? = nil, model: String? = nil, effort: String? = nil, place: Place? = nil, peer: String? = nil) {
        (self.harness, self.model, self.effort, self.place, self.peer) = (harness, model, effort, place, peer)
    }

    /// The page's `chat.startPick` params; nil for one naming no agent and no place. Values past the
    /// app's bounds (as `newTab.remember` takes them) are dropped.
    public init?(params: JSONValue) {
        func text(_ key: String, max: Int) -> String? {
            guard let value = params[key]?.stringValue, !value.isEmpty, value.count <= max else { return nil }
            return value
        }
        harness = text("harness", max: 128)
        model = text("model", max: 256)
        effort = text("effort", max: 128)
        place = text("place", max: 16).flatMap(Place.init(rawValue:))
        peer = place == .machine ? text("peer", max: 256) : nil
        if place == .machine, peer == nil { place = nil }
        if harness == nil, place == nil { return nil }
    }
}

/// The last ``AgentChatStartPick`` each chat page sent, by its tab (the page's ``AgentPaneModel/tabKey``:
/// for a Mac tab that shows a Cloud chat in place, the Cloud chat's tab). Memory only: a page sends it
/// again once it draws its chat.
@MainActor
public final class AgentChatStartPicks {
    public static let shared = AgentChatStartPicks()
    /// The op a chat page sends (``AgentPageProvider``).
    public nonisolated static let method = "chat.startPick"
    /// Most tabs kept; past it the oldest note goes.
    static let limit = 512

    private var picks: [String: AgentChatStartPick] = [:]
    private var order: [String] = []

    init() {}

    /// Keeps `pick` for tab `tab`; nil forgets it (the page shows no started chat now).
    public func note(_ pick: AgentChatStartPick?, tab: String) {
        order.removeAll { $0 == tab }
        guard let pick else { picks[tab] = nil; return }
        picks[tab] = pick
        order.append(tab)
        if order.count > Self.limit { picks[order.removeFirst()] = nil }
    }

    /// What tab `tab`'s chat starts a split's new chat as, if its page said.
    public func pick(for tab: String) -> AgentChatStartPick? { picks[tab] }
}
