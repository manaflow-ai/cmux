#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import CmuxTelemetryUplink
import Observation
import SwiftUI

/// A conversation of the Mac's Home list other than the Mac Chief's, over
/// its own `chief` channel to that Mac (``MacHomeFeed/session(for:)``).
struct MacConversationScreen: View {
    struct SessionKey: Hashable {
        let route: MacConversationRoute
        let epoch: Int
        let retry: Int
        // First-open failures have no cached session, so reconnect need not bump the epoch.
        let hasRows: Bool
        let homeProblem: String?
    }

    let route: MacConversationRoute
    let feed: MacHomeFeed
    let macID: String?
    let reconnect: ((String) async -> Void)?
    @State private var loader = MacConversationLoader()
    /// The conversation as this phone last saw it, while its channel opens (``MacHomeFeed/keptSession(for:)``).
    @State private var kept: ChiefSession?

    /// The kept conversation, once it has a message to show: never an empty conversation for
    /// one that has messages (the user, 2026-11-09).
    private var shownKept: ChiefSession? {
        guard let kept, kept.lastMessage != nil else { return nil }
        return kept
    }

    var body: some View { screenBody.tracksFeatureUsage(.chat) }

    @ViewBuilder private var screenBody: some View {
        Group {
            // One branch for the kept and the live session: the screen stays as it goes live.
            // A failed first open shows the conversation too (its title, what this phone kept and
            // the composer) under its bar's "Not connected" and Try Again, never a full-screen error.
            if let session = loader.session ?? shownKept {
                ChiefConversationScreen(session: session)
            } else {
                CmuxSpinner(role: .page).accessibilityIdentifier("home.conversation.loading")
                    // The conversation's own bar while it opens (system Back and its "…"), so the
                    // push morphs the root's items into these, and the conversation takes them over
                    // in place once it loads: an empty bar slid in, then the items popped in.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationBarOwned(.visible)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
                            .sharedBackgroundVisibility(.hidden)
                        ToolbarItem(placement: .topBarTrailing) {
                            Image(systemName: ChiefPageMenu.symbol)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .accessibilityHidden(true)
                        }
                    }
            }
        }
        // Owned by the screen: a retry button disappearing cannot cancel the load it requested.
        .task(id: SessionKey(route: route, epoch: feed.sessionEpoch, retry: loader.retryID,
                             hasRows: feed.rows != nil, homeProblem: feed.problem)) {
            if loader.session == nil { kept = feed.keptSession(for: route, orEmpty: true) }
            // A dropped link keeps the open conversation on screen with its bar's Try Again
            // (CMUX-30), never a full-screen error over the transcript and the composer.
            await loader.load({ try await feed.session(for: route) }, fallback: kept, tryAgain: { [loader, feed, macID, reconnect] in
                Task { @MainActor in
                    await loader.retry(macID: macID, reconnect: reconnect, refresh: { await feed.refresh() })
                }
            })
        }
        .onChange(of: loader.isStale) { _, stale in
            guard stale else { return }
            AccessibilityNotification.Announcement(MacConversationLoader.staleTitle).post()
        }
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
    static var staleTitle: String { String(localized: "Not connected to your Mac", bundle: .module) }
    /// The bar's line under it: what is shown and what happens to a send.
    static var staleReason: String {
        String(localized: "What you send waits until it reconnects.", bundle: .module)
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
#endif
