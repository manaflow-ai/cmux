import Foundation
import Observation

/// The find bar's "search full tmux history" action for one mirrored pane.
///
/// A mirrored pane's surface holds the attach seed's newest rows plus whatever
/// arrived live, so find stops short of older tmux history. ``load()`` repaints
/// the surface with the whole history and then runs the open search again, so
/// the match count and Return/Shift-Return (and copy mode's `n`/`N`) cover it.
/// The find-bar button and Option-Return in the find field both go through this
/// one path.
///
/// There is one per mirrored pane, owned by its session mirror
/// (``RemoteTmuxSessionMirror/fullHistorySearch(forPane:)``), so a find bar that is
/// rebuilt (a new find session, or a portal reparent mid-load) shows the same load.
/// The mirror calls ``historyWasReseeded()`` when another seed repaints the pane's
/// scrollback, which replaces the loaded history.
@MainActor
@Observable
final class RemoteTmuxFullHistorySearch {
    /// Where the load stands.
    enum State: Equatable {
        case notLoaded
        case loading
        case loaded(historyRows: Int, truncated: Bool)
        case alternateScreen
        case failed
    }

    private(set) var state: State = .notLoaded
    /// Whether the running load's own rows have reached the surface.
    @ObservationIgnored private var loadRowsPainted = false
    /// Whether another seed repainted the scrollback after the running load's rows did.
    @ObservationIgnored private var loadRowsReplaced = false
    @ObservationIgnored private let reseed: @MainActor () async -> RemoteTmuxFullHistorySeedOutcome
    /// Runs the surface's open search again over the new rows. The find bar sets it each
    /// time it is built, since the search it reruns belongs to that find session.
    @ObservationIgnored var rerunSearch: @MainActor () -> Void

    /// - Parameters:
    ///   - reseed: repaints the pane with its full history.
    ///   - rerunSearch: runs the surface's open search again over the new rows.
    init(
        reseed: @escaping @MainActor () async -> RemoteTmuxFullHistorySeedOutcome,
        rerunSearch: @escaping @MainActor () -> Void
    ) {
        self.reseed = reseed
        self.rerunSearch = rerunSearch
    }

    /// Loads the full history unless a load is already running. Returns whether
    /// this call loaded it.
    @discardableResult
    func load() async -> Bool {
        guard state != .loading else { return false }
        state = .loading
        loadRowsPainted = false
        loadRowsReplaced = false
        let outcome = await reseed()
        // The surface now holds a newer seed's rows, so this load's counts describe
        // history that is gone. The open search may have run over the load's rows, so
        // run it again over the ones there now.
        if loadRowsReplaced {
            state = .notLoaded
            rerunSearch()
            return false
        }
        switch outcome {
        case let .loaded(historyRows, truncated):
            state = .loaded(historyRows: historyRows, truncated: truncated)
            rerunSearch()
            return true
        case .alternateScreen:
            state = .alternateScreen
            return false
        case .failed:
            state = .failed
            return false
        }
    }

    /// Forgets how the last load ended, because another seed (a reconnect, or a reattach)
    /// repainted the pane's scrollback with its newest rows. During a load, a repaint
    /// before the load's own rows is painted over by them and changes nothing; one after
    /// them leaves the load ending as not loaded.
    func historyWasReseeded() {
        guard state != .loading else {
            if loadRowsPainted { loadRowsReplaced = true }
            return
        }
        state = .notLoaded
    }

    /// Notes that the running load's own rows reached the surface. The mirror calls this
    /// when it paints the load's seed.
    func loadRowsWerePainted() {
        guard state == .loading else { return }
        loadRowsPainted = true
    }
}
