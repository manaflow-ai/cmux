import CmuxNextCompat
public import Foundation

/// Session Info's Remote Control switch (Environment section): whether cmux on the person's iPhone
/// may open this Mac's agent chats, as Claude desktop's Remote Control lets a phone continue a
/// local session. It is one app-wide switch, the iPhone host's `mobile.allowIPhoneConnections`: on,
/// every chat on this Mac is reachable from the person's iPhone; off, none is. Every chat's row shows
/// and writes that same switch (Leo: "just go all or nothing"). The host owns the instance and sets
/// ``state`` and ``set``; the App gives it to every chat page's model. Each page gets the
/// state at load and handshake (`remoteControl`), and again on every change. Nil state (no account
/// signed in, or a build with no iPhone host) sends null, and the page draws no row. It lives as
/// long as the app: no deinit cancels ``follow()``'s task, which holds it weakly.
@MainActor
public final class AgentPaneRemoteControl {
    public init() {}

    /// The switch as the page shows it.
    public nonisolated struct State: Equatable, Sendable {
        public var on: Bool
        public init(on: Bool) { self.on = on }
    }

    @MainActor
    private final class Subscriber {
        weak var target: AnyObject?
        let push: @MainActor (AgentPaneRemoteControl) -> Void
        init(target: AnyObject, push: @escaping @MainActor (AgentPaneRemoteControl) -> Void) {
            self.target = target
            self.push = push
        }
    }

    /// The switch now, read through Observation (the App reads its settings and the iPhone host);
    /// nil while this Mac cannot serve phones.
    public var state: @MainActor () -> State? = { nil } {
        didSet { observation?.cancel(); observation = nil; follow(); pushToAll() }
    }
    /// Writes the switch as the person's own change (the App's settings write, `by: .user`).
    public var set: (@MainActor (Bool) async throws -> Void)?

    /// The subscribers pushed so far, keyed by identity and held weakly, for pushes on a change.
    private var subscribers: [ObjectIdentifier: Subscriber] = [:]
    private var observation: Task<Void, Never>?

    /// Registers `target` weakly to receive future changes to ``state`` and ensures observation is active.
    public func register(_ target: AnyObject, onPush: @escaping @MainActor (AgentPaneRemoteControl) -> Void) {
        subscribers = subscribers.filter { $0.value.target != nil }
        subscribers[ObjectIdentifier(target)] = Subscriber(target: target, push: onPush)
        follow()
    }

    private func pushToAll() {
        subscribers = subscribers.filter { $0.value.target != nil }
        for subscriber in subscribers.values where subscriber.target != nil {
            subscriber.push(self)
        }
    }

    private func follow() {
        guard observation == nil else { return }
        // task-owner: app-lifetime (one shared instance); event-driven (Observation on the setting
        // and the iPhone host's account). Cancelled and restarted when the iPhone host sets ``state``.
        observation = Task { [weak self] in
            var last: State??
            for await now in ObservationStream({ [weak self] in self?.state() }) {
                guard let self else { return }
                if last == .some(now) { continue }
                // The first value is the one already given to each client on registration.
                if last != nil { pushToAll() }
                last = .some(now)
            }
        }
    }
}
