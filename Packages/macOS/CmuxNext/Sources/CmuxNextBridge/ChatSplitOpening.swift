public import CmuxNextDaemon
public import Foundation
public import Observation

/// One header click. Only a tab made during the synchronous action, or the surface returned
/// by that action's creation, can belong to it. A later workspace snapshot alone proves nothing.
@MainActor
@Observable
public final class ChatSplitOpening {
    public let id: String
    @ObservationIgnored private weak var store: DaemonStore?
    private let chat: String
    private let epoch: Int
    private let matches: @MainActor (TabModel) -> Bool
    @ObservationIgnored private var before: Set<String>
    @ObservationIgnored private var target: String?
    private var reply: SurfaceID?

    public init(id: String, chat: String, store: DaemonStore, tabs: [TabModel],
                matches: @escaping @MainActor (TabModel) -> Bool) {
        self.id = id
        self.chat = chat
        self.store = store
        epoch = store.connectionEpoch
        before = Set(tabs.map(\.id))
        self.matches = matches
    }

    fileprivate func belongs(to chat: String, in store: DaemonStore) -> Bool {
        self.store === store && self.chat == chat && epoch == store.connectionEpoch
    }

    public func run(in requests: ChatSplitRequests, _ action: () -> Void) {
        requests.withOpening(self, action)
        guard reply == nil, let store, epoch == store.connectionEpoch, let tabs = store.tabs(inWorkspaceHolding: chat) else { return }
        let added = tabs.filter { !before.contains($0.id) && matches($0) }
        if added.count == 1 { bind(added[0]) }
    }

    private func bind(_ tab: TabModel) {
        target = tab.id
        before.removeAll()
    }

    /// The create reply can precede the store update or follow it. Observe the reply as well
    /// as the workspace, and never resolve a numeric surface on a different connection.
    public func created(_ surface: SurfaceID, in store: DaemonStore) {
        guard self.store === store, epoch == store.connectionEpoch, reply == nil else { return }
        reply = surface
        if target == nil, let tab = store.tab(surface: surface) { resolve(tab) }
    }

    private func resolve(_ tab: TabModel) {
        // Reject a reply pointing at a pre-existing or wrong-kind tab permanently, even if
        // another tab later uses that surface.
        guard !before.contains(tab.id), matches(tab) else {
            store = nil
            return
        }
        bind(tab)
    }

    public func tab(in tabs: [TabModel], chat: String, store: DaemonStore) -> TabModel? {
        guard self.store === store, self.chat == chat else { return nil }
        if let target {
            if let same = tabs.first(where: { $0.id == target }) { return matches(same) ? same : nil }
            // A stand-in's replacement is named by its transaction, even when the tab has
            // already moved to another pane. Never transfer ownership on kind or order alone.
            guard ProvisionalTab.isProvisional(target), epoch == store.connectionEpoch,
                  let made = tabs.first(where: { tab in
                      guard matches(tab), let pane = store.pane(containing: tab.surface) else { return false }
                      return store.creations.became(standIn: target, tab: tab.id, in: pane)
                  }) else { return nil }
            bind(made)
            return made
        }
        guard let reply, epoch == store.connectionEpoch,
              let tab = tabs.first(where: { $0.surface == reply }) else { return nil }
        resolve(tab)
        return target == nil ? nil : tab
    }
}

/// Cloud tools make one extra round trip through the chat page. Match that page's
/// request once, before placement starts, and bind only the actual create completion.
/// Like CloudToolPlaces, expire unanswered requests. Never transfer between stores.
@MainActor
public final class ChatSplitRequests {
    /// The registry dispatches synchronously on the main actor. Capture this value at dispatch
    /// (also before queuing a right-column turn), never look it up when a reply arrives.
    public private(set) var current: ChatSplitOpening?

    public func withOpening<T>(_ opening: ChatSplitOpening?, _ body: () -> T) -> T {
        let previous = current
        current = opening
        defer { current = previous }
        return body()
    }

    private struct Pending {
        weak var opening: ChatSplitOpening?
        let browser: Bool
        let address: String?
        let at: ContinuousClock.Instant
    }

    /// Record a terminal surface before continuing the original placement callback.
    public func recording(in store: DaemonStore, then: (@MainActor (SurfaceID) -> Void)?) -> (@MainActor (SurfaceID) -> Void)? {
        guard let current else { return then }
        return { [weak store] surface in
            if let store { current.created(surface, in: store) }
            then?(surface)
        }
    }

    private var pending: [UUID: Pending] = [:]

    public init() {}

    /// Direct page clicks send the same tool and address as a header command.
    /// Only the page echo of this particular command may claim its creation.
    public func expect(chat: String, store: DaemonStore, browser: Bool, address: String?,
                       now: ContinuousClock.Instant = .now) -> UUID? {
        guard let opening = current, opening.belongs(to: chat, in: store) else { return nil }
        pending = pending.filter { $0.value.opening != nil && now - $0.value.at <= .seconds(20) }
        let id = UUID()
        pending[id] = Pending(opening: opening, browser: browser, address: address, at: now)
        return id
    }

    public func take(_ id: UUID?, chat: String, store: DaemonStore, browser: Bool, address: String?,
                     now: ContinuousClock.Instant = .now) -> ChatSplitOpening? {
        guard let id, let request = pending[id], now - request.at <= .seconds(20),
              request.browser == browser, request.address == address,
              let opening = request.opening, opening.belongs(to: chat, in: store) else { return nil }
        pending.removeValue(forKey: id)
        return opening
    }
}
