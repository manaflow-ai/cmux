/// Which of cmux's tabs a pane is: the id that outlives the helper's process, cmux's and the tab's own closing (a
/// `cmux://tab/` link reopens it). The app's tab store says it (``RemoteLayerPanes/place(_:as:)``); a pane never
/// guesses it from what is on screen.
@MainActor
public final class RemoteLayerTabIdentity {
    public enum Place: Equatable, Sendable {
        /// The daemon makes the tab: its id comes with the reply.
        case creating
        /// The daemon's tab `id`. `lasting`: on this Mac's daemon, so this cmux finds it again; a tab of another
        /// machine's workspace never starts this Mac's program again.
        case tab(String, lasting: Bool)
        /// A tab of this app only, gone when it closes.
        case appOnly
    }

    public private(set) var place: Place = .appOnly
    /// Whether the tab is in an incognito window, read as its pane opens.
    var isIncognito: @MainActor () -> Bool = { false }
    private var waiting: [@MainActor () -> Void] = []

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
        let ready = waiting
        waiting = []
        for body in ready { body() }
    }

    /// Runs `body` once the daemon made the tab: now, unless it still does.
    func whenSettled(_ body: @escaping @MainActor () -> Void) {
        if place == .creating { waiting.append(body) } else { body() }
    }
}
