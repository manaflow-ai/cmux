import Observation

/// Home retries the owner's loader even when reconnect is unavailable (previews or a live link).
@MainActor
struct HomeRetryAction {
    let feed: MacHomeFeed
    let reconnect: ((String) async -> Void)?
    let refresh: @MainActor () async -> Void

    /// `refresh` defaults to the feed's ``MacHomeFeed/reload()``: the retry ends when the read answers.
    init(feed: MacHomeFeed, reconnect: ((String) async -> Void)? = nil, refresh: (@MainActor () async -> Void)? = nil) {
        self.feed = feed
        self.reconnect = reconnect
        self.refresh = refresh ?? { await feed.reload() }
    }

    func retry(macID: String?, reconnectNeeded: Bool) async {
        if reconnectNeeded, let macID { await reconnect?(macID) }
        guard !Task.isCancelled else { return }
        await refresh()
    }
}

/// One Home retry at a time. A retry asked for while one runs (a pull to refresh while Home's own
/// retry on arriving still dials the Mac) starts nothing: it waits for the running one and ends with
/// it, so the pull's wheel turns until the Mac has answered instead of shrinking away at once (Aziz,
/// 2026-12-05: Mail's refresh holds while it connects and checks). Cancelling the retry that started
/// it cancels the work; one that only waits stops waiting.
@MainActor
final class HomeRetryRun {
    private var running: Task<Void, Never>?
    /// Times `run` started work (tests).
    private(set) var started = 0

    var isRunning: Bool { running != nil }

    /// Returns when the running retry ends (at once with none).
    func waitForRunning() async {
        await running?.value
    }

    func run(_ work: @escaping @MainActor () async -> Void) async {
        if let running {
            await running.value
            return
        }
        started += 1
        let task = Task { @MainActor in await work() }
        running = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        running = nil
    }
}

/// The screen owns the task; this state only publishes the latest load's result.
///
/// A conversation that was open keeps showing when the Mac's link drops
/// (CMUX-30): its last messages stay on screen, marked as not live by the
/// conversation's own bar (``ChiefSession/status``), instead of a full-screen
/// error. Only a first open with nothing to show fails (``failed``).
@MainActor
@Observable
final class MacConversationLoader {
    private(set) var session: ChiefSession?
    private(set) var failed = false
    /// ``session`` is the last one read from the Mac, not a live one.
    private(set) var isStale = false
    private(set) var retryID = 0
    @ObservationIgnored private var generation = 0

    /// The bar's title over a conversation kept from a dropped link.
    static var staleTitle: String { String(localized: "Not connected to your Mac") }
    /// The bar's line under it: what is shown and what happens to a send.
    static var staleReason: String {
        String(localized: "What you send waits until it reconnects.")
    }


    func retry(macID: String?, reconnect: ((String) async -> Void)?, refresh: (@MainActor () async -> Void)? = nil) async {
        if let macID { await reconnect?(macID) }
        guard !Task.isCancelled else { return }
        if let refresh { await refresh() }
        guard !Task.isCancelled else { return }
        retryID += 1
    }

    /// Loads the route's session. The session shown keeps showing while it loads;
    /// on a failure it stays, marked stale, with `tryAgain` on its bar. A first open that fails
    /// shows `fallback` the same way (what this phone kept, or an empty conversation), never a
    /// full-screen error over the title and the composer (the user, 2026-11-13).
    func load(_ sessionForRoute: @MainActor () async throws -> ChiefSession,
              fallback: ChiefSession? = nil,
              tryAgain: (@MainActor () -> Void)? = nil) async {
        generation += 1
        let mine = generation
        let previous = session
        failed = false
        do {
            let loaded = try await sessionForRoute()
            guard mine == generation, !Task.isCancelled else { return }
            if let previous, previous !== loaded {
                Self.clearStale(previous)
            }
            Self.clearStale(loaded)
            session = loaded
            isStale = false
        } catch {
            guard mine == generation, !Task.isCancelled else { return }
            if let shown = previous ?? fallback {
                Self.markStale(shown, tryAgain: tryAgain)
                session = shown
                isStale = true
            } else {
                failed = true
            }
        }
    }

    /// Marks `session` as the last one read from a Mac that is not connected now.
    static func markStale(_ session: ChiefSession, tryAgain: (@MainActor () -> Void)?) {
        session.unavailableTitle = staleTitle
        session.reconnect = tryAgain
        // One line whether or not kept messages are in yet (they can still be loading off the main thread).
        session.status = staleReason
    }

    private static func clearStale(_ session: ChiefSession) {
        guard session.unavailableTitle == staleTitle else { return }
        session.unavailableTitle = nil
        session.reconnect = nil
        session.status = nil
    }
}
