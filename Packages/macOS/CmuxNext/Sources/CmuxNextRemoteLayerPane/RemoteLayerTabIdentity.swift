/// Which of cmux's tabs a pane is: the id that outlives the helper's process, cmux's and the tab's own closing (a
/// `cmux://tab/` link reopens it). The app's tab store says it (``RemoteLayerPanes/place(_:as:)``); a pane never
/// guesses it from what is on screen.
@MainActor
public final class RemoteLayerTabIdentity {
    public enum Place: Equatable, Sendable {
        /// The daemon makes the tab: its id comes with the reply.
        case creating
        /// The daemon's tab `id`. `lasting`: on this Mac's daemon, so this cmux finds it again; a tab of another
        /// machine's workspace never starts this Mac's program again, so nothing is kept for it.
        case tab(String, lasting: Bool)
        /// A tab of this app only, gone when it closes.
        case appOnly
    }

    public private(set) var place: Place = .appOnly
    private var waiters: [CheckedContinuation<String?, Never>] = []

    /// The id `cmux tab` commands know the tab by; nil when it has none (yet).
    var storeTab: String? {
        if case .tab(let id, _) = place { return id }
        return nil
    }

    /// The tab's lasting id; nil when it has none (yet).
    var instance: String? {
        guard case .tab(let id, lasting: true) = place, id.hasPrefix("tab_") else { return nil }
        return id
    }

    func set(_ place: Place) {
        self.place = place
        guard place != .creating else { return }
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume(returning: instance) }
    }

    /// The tab's lasting id once the daemon made the tab.
    func settled() async -> String? {
        guard place == .creating else { return instance }
        return await withCheckedContinuation { waiters.append($0) }
    }
}
