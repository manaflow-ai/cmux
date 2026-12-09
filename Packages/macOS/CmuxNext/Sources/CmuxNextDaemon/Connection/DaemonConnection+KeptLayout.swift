import Foundation

/// One kept tab to restart (the next launch after End Sessions, Keep Layout): a dead terminal
/// tab with the workspace store's `relaunch` record. `restart-tab` gives it a new shell in place,
/// under the same terminal id: the tab id, its slot, name, pin and group stay, and the shell
/// starts in the record's directory (else home), so the pane, its split and ratio never change.
public struct KeptTabRelaunch: Sendable, Equatable {
    public var surface: SurfaceID

    /// The kept tabs of `tree` to restart on connect, in tree order. Legacy parked
    /// tabs are included so relaunch does not wait for a workspace click. Tabs in a
    /// protected folder still wait for their workspace's first show.
    public static func steps(tree: DaemonTree, home: String? = nil) -> [KeptTabRelaunch] {
        var steps: [KeptTabRelaunch] = []
        for workspace in tree.workspaces {
            for screen in workspace.screens {
                for pane in screen.panes {
                    for tab in pane.tabs {
                        guard tab.kind == .pty, tab.dead, let relaunch = tab.relaunch,
                              relaunch.startsInBackground(home: home) else { continue }
                        steps.append(KeptTabRelaunch(surface: tab.surface))
                    }
                }
            }
        }
        return steps
    }
}

/// What `relaunchKeptTabs` did.
public struct KeptTabsRelaunched: Sendable, Equatable {
    public var relaunched: Int
    /// One line per kept tab that failed (it stays dead).
    public var failures: [String]
    /// The kept tabs that failed.
    public var failedSurfaces: Set<SurfaceID> = []
}

/// The kept tabs of the first tree a connection fetched, for that connection's one relaunch.
///
/// A connect's relaunch asked for the whole tree again (`list-workspaces`), beside the snapshot the store asks for:
/// two replies that grow with the session per connect (6.8 MB each at 1,484 workspaces, 0.2 to 0.46 s of the
/// daemon each). The connection's first tree answers both. A later call on the same connection (nothing calls
/// one in the app) reads the tree again: this record is the state at connect, not now.
struct KeptTabsOfFirstTree {
    /// The connection attempt whose first tree was fetched, and that tree's kept tabs until the relaunch takes them.
    private(set) var fetched: UInt64?
    private var steps: [KeptTabRelaunch]?
    /// The connection attempt whose relaunch ran.
    private var relaunched: UInt64?

    /// Keeps the kept tabs of connection attempt `serial`'s first tree until its relaunch takes them. Also when the
    /// relaunch asked first and waits for this very fetch (``Source/firstTree``): it takes them when the fetch ends
    /// (``takeAfterFetch(serial:)``). Dropping them then made that relaunch read the whole tree a second time.
    mutating func noteFirstTree(_ tree: DaemonTree, serial: UInt64) {
        guard fetched != serial else { return }
        fetched = serial
        steps = KeptTabRelaunch.steps(tree: tree)
    }

    /// What connection attempt `serial`'s relaunch does for its tabs.
    enum Source: Equatable {
        /// The first tree named them.
        case steps([KeptTabRelaunch])
        /// No tree was fetched on this connection yet: the relaunch fetches the snapshot the store takes next.
        case firstTree
        /// Not this connection's first relaunch: the tree as it is now.
        case freshTree
    }

    mutating func take(serial: UInt64) -> Source {
        guard relaunched != serial else { return .freshTree }
        relaunched = serial
        guard fetched == serial else { return .firstTree }
        defer { steps = nil }
        return steps.map(Source.steps) ?? .freshTree
    }

    /// The kept tabs of connection attempt `serial`'s first tree, for the relaunch that waited for its fetch
    /// (``Source/firstTree``); nil when that fetch failed or was another attempt's.
    mutating func takeAfterFetch(serial: UInt64) -> [KeptTabRelaunch]? {
        guard fetched == serial else { return nil }
        defer { steps = nil }
        return steps
    }

    /// Whole-tree requests (`list-workspaces`) the connection sent since creation.
    var treeRequests = 0
    /// Whole-tree fetches in flight, and the relaunch that waits for the first to end.
    var fetchesInFlight = 0
    var waiters: [CheckedContinuation<Void, Never>] = []
}

extension DaemonConnection {
    /// The kept tabs to restart, from this connection's first tree when this is its first relaunch.
    private func keptTabSteps() async throws -> [KeptTabRelaunch] {
        guard let serial = ready?.serial else { return KeptTabRelaunch.steps(tree: try await listWorkspaces()) }
        switch keptTabs.take(serial: serial) {
        case .steps(let steps):
            return steps
        case .freshTree:
            return KeptTabRelaunch.steps(tree: try await listWorkspaces())
        case .firstTree:
            // No fetch on its way (the store asks a frame after the connect, or nothing drives a store): start the
            // one the store's first snapshot of this connection takes (`snapshot()`), as it takes the launch's
            // prefetch. Then one whole-tree request serves the connect, whichever of the two asked first.
            if keptTabs.fetchesInFlight > 0 {
                await withCheckedContinuation { keptTabs.waiters.append($0) }
            } else {
                prefetchSnapshot() // keeps the launch's own prefetch when that has not started to run yet
                if let fetch = prefetchedSnapshot?.fetch { _ = try? await fetch.value }
            }
            if let steps = keptTabs.takeAfterFetch(serial: serial) { return steps }
            return KeptTabRelaunch.steps(tree: try await listWorkspaces())
        }
    }

    /// The whole tree, as one reply that grows with the session: for a caller that needs every workspace.
    public func listWorkspaces() async throws -> DaemonTree {
        noteTreeRequest()
        return try await request(ListWorkspacesRequest())
    }

    /// Whole-tree requests (`list-workspaces`) sent since creation: a connect costs one (tests count it).
    public var treeRequests: Int { keptTabs.treeRequests }
    func noteTreeRequest() { keptTabs.treeRequests += 1 }

    /// A whole-tree fetch began (`fetchSnapshot`).
    func treeFetchBegan() { keptTabs.fetchesInFlight += 1 }

    /// A whole-tree fetch ended, with a tree or not: a relaunch that waited for it goes on.
    func treeFetchEnded() {
        keptTabs.fetchesInFlight -= 1
        let waiting = keptTabs.waiters
        keptTabs.waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    /// The kept-tab restarts `relaunchKeptTabs` keeps in flight.
    static let keptTabRestartsInFlight = 8

    /// Restarts a shell in every kept tab, in parallel (up to `keptTabRestartsInFlight`): each
    /// `restart-tab` answers when its worker started, so the kept tabs restart together, each in its own slot,
    /// and each pane maps its restored tabs once, not once per create, move and close in turn
    /// (cx-8w027.23). A tab that fails stays dead and is reported; the rest continue.
    @discardableResult
    public func relaunchKeptTabs() async throws -> KeptTabsRelaunched {
        let steps = try await keptTabSteps()
        let failures = await withTaskGroup(of: (SurfaceID, String)?.self) { group in
            // At most `keptTabRestartsInFlight` at once: each restart starts a host and a shell.
            var pending = steps.makeIterator()
            for step in steps.prefix(Self.keptTabRestartsInFlight) {
                _ = pending.next()
                group.addTask { await self.restart(step) }
            }
            var failures: [(SurfaceID, String)] = []
            for await failure in group {
                if let failure { failures.append(failure) }
                if let step = pending.next() { group.addTask { await self.restart(step) } }
            }
            return failures
        }
        return KeptTabsRelaunched(relaunched: steps.count - failures.count, failures: failures.map(\.1),
                                  failedSurfaces: Set(failures.map(\.0)))
    }

    /// One kept tab's `restart-tab`: nil when the daemon took it, else the tab and the failure line.
    private func restart(_ step: KeptTabRelaunch) async -> (SurfaceID, String)? {
        do {
            _ = try await request(RestartTabRequest(surface: step.surface))
            return nil
        } catch {
            return (step.surface, "surface \(step.surface.rawValue): \(error)")
        }
    }
}
