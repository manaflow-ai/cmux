/// The places waiting for a Cloud v2 chat's page to open a machine terminal or machine browser (``CloudToolPlace``).
/// The App asks the page (`cloudTool:`), the page answers with `tab.open` a moment later, and the tab then lands in
/// the place kept here. One place per chat and kind; a newer ask replaces it, and one the page never answered (a
/// chat that is not connected says so and opens nothing) is forgotten after ``life``, so a later click on the
/// chat's own Terminal never lands in a stale pane. `Pane` is held weakly: a pane closed meanwhile is no place.
@MainActor
public final class CloudToolPlaces<Pane: AnyObject> {
    // A generic main-actor class: its isolated deinit crashes the Release optimizer (#23050).
    nonisolated deinit {}

    /// A kept place: the pane the open came from, where in it, and what runs once the tab is made (a New Tab page
    /// closing itself).
    public struct Held {
        public var pane: Pane
        public var place: CloudToolPlace
        public var landed: (@MainActor () -> Void)?
    }

    private struct Pending {
        weak var pane: Pane?
        var place: CloudToolPlace
        var landed: (@MainActor () -> Void)?
        var at: ContinuousClock.Instant
    }

    private nonisolated struct Key: Hashable {
        var chat: String
        var browser: Bool
    }

    /// How long a place waits for the page's `tab.open`.
    public static var life: Duration { .seconds(20) }

    private var pending: [Key: Pending] = [:]
    private let now: @MainActor () -> ContinuousClock.Instant

    public init(now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    /// The next machine terminal (`browser` false) or machine browser of chat tab `chat` lands at `place` of `pane`.
    /// ``CloudToolPlace/besideChat`` keeps nothing: that is where the page's open lands by itself.
    public func expect(_ place: CloudToolPlace, in pane: Pane, chat: String, browser: Bool, landed: (@MainActor () -> Void)? = nil) {
        let key = Key(chat: chat, browser: browser)
        guard place != .besideChat else { pending[key] = nil; return }
        pending[key] = Pending(pane: pane, place: place, landed: landed, at: now())
    }

    /// The place kept for chat tab `chat`'s next tool of that kind, once: nil when none was asked, it waited longer
    /// than ``life``, or its pane is gone.
    public func take(chat: String, browser: Bool) -> Held? {
        guard let held = pending.removeValue(forKey: Key(chat: chat, browser: browser)),
              now() - held.at <= Self.life, let pane = held.pane else { return nil }
        return Held(pane: pane, place: held.place, landed: held.landed)
    }

    /// Forgets the place kept for chat tab `chat`'s next tool of that kind (the page opened nothing).
    public func forget(chat: String, browser: Bool) {
        pending[Key(chat: chat, browser: browser)] = nil
    }
}
