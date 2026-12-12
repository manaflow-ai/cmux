public import CmuxNextDaemon

/// The daemon side of a person's new browser tab (`new-frontend-browser-tab`, PL-cef-tab): a
/// stand-in tab is in the pane's store in the caller's turn, so the app shows it, selected and with
/// its page, in the key's frame (target < 10 ms, both engines), and the request runs behind it.
///
/// `new-frontend-browser-tab` takes no transaction: the daemon's `tab-added` that comes before
/// its reply is hidden by a guess (``ProvisionalTab/matched(_:in:)``) until the reply names it.
/// On the reply the daemon's tab takes the stand-in's place in one apply
/// (``ProvisionalTab/created(_:surface:in:)``); in that same turn `handOver` moves whatever the
/// app made for the stand-in (its page) to the daemon's tab, before any view sees the swap. A
/// refusal rejects the intent (the stand-in goes); a stand-in closed first is a cancelled creation
/// (`CancelledCreation`: the daemon's tab closes once named).
public struct NewBrowserTabCommand: Sendable {
    /// The pane the tab goes in.
    public let pane: PaneID
    /// The address the tab opens.
    public let url: String
    /// Its engine tag (`cef`, `webkit`).
    public let engine: String
    /// Its browser profile id; nil is `default`.
    public let profile: String?
    /// The tab surface the stand-in appears right after (nil: end of the pane).
    public let after: SurfaceID?
    /// Optional initial title (e.g. an adopted page's live title); nil falls back to `url`.
    public let title: String?

    /// - Parameters:
    ///   - pane: the pane the new tab goes in.
    ///   - url: the address it opens.
    ///   - engine: its engine tag (`cef`, `webkit`).
    ///   - profile: its browser profile id, nil for `default`.
    ///   - after: the tab surface the stand-in goes right after, or nil for the end.
    ///   - title: optional initial title for the stand-in tab.
    public init(pane: PaneID, url: String, engine: String, profile: String?,
                after: SurfaceID? = nil, title: String? = nil) {
        self.pane = pane
        self.url = url
        self.engine = engine
        self.profile = profile
        self.after = after
        self.title = title
    }

    /// The stand-in tab, and the work that creates the daemon's tab.
    public struct Pending {
        /// The stand-in's tab id (`TabModel.id`), shown in the pane when `intendNow` returns.
        public let tab: String
        /// Its surface.
        public let surface: SurfaceID
        private let run: @MainActor (_ create: @escaping @MainActor () async throws -> SurfaceID,
                                     _ handOver: @MainActor (SurfaceID) -> Void) async throws -> SurfaceID
        private let defaultCreate: (@MainActor () async throws -> SurfaceID)?
        /// Drops the stand-in if `send` was never called (no-op once settled or rejected).
        public let reject: @MainActor () -> Void

        fileprivate init(tab: String, surface: SurfaceID,
                         defaultCreate: (@MainActor () async throws -> SurfaceID)? = nil,
                         run: @escaping @MainActor (_ create: @escaping @MainActor () async throws -> SurfaceID,
                                                    _ handOver: @MainActor (SurfaceID) -> Void) async throws -> SurfaceID,
                         reject: @escaping @MainActor () -> Void) {
            self.tab = tab
            self.surface = surface
            self.defaultCreate = defaultCreate
            self.run = run
            self.reject = reject
        }

        /// Runs the create given to ``NewBrowserTabCommand/intendNow(on:create:)``; `handOver` runs
        /// in the turn the daemon's tab takes the stand-in's place (not for a cancelled stand-in).
        @MainActor
        public func send(_ handOver: @MainActor (SurfaceID) -> Void) async throws -> SurfaceID {
            guard let defaultCreate else { throw NewBrowserTabCancelled() }
            return try await run(defaultCreate, handOver)
        }

        /// Runs `create`; returns the daemon's tab. `handOver` runs in the turn the daemon's tab
        /// takes the stand-in's place (not for a cancelled stand-in). Throws the create's error
        /// (the stand-in is gone then) or ``NewBrowserTabCancelled``.
        @MainActor
        public func send(_ create: @escaping @MainActor () async throws -> SurfaceID,
                         handOver: @MainActor (SurfaceID) -> Void) async throws -> SurfaceID {
            try await run(create, handOver)
        }
    }

    /// Shows the stand-in now (the store's intent log), before any await. `create` sends
    /// `new-frontend-browser-tab` and returns the daemon's surface.
    @MainActor
    public func intendNow(on daemon: DaemonService, create: @escaping @MainActor () async throws -> SurfaceID) -> Pending {
        intendNow(on: daemon, provisional: nil, defaultCreate: create)
    }

    /// Shows the stand-in now (the store's intent log), before any await; the caller passes `create`
    /// to ``Pending/send(_:handOver:)`` (e.g. after `BrowserTabOpeners` computes the daemon `after` slot).
    @MainActor
    public func intendNow(on daemon: DaemonService, provisional: ProvisionalTab? = nil) -> Pending {
        intendNow(on: daemon, provisional: provisional, defaultCreate: nil)
    }

    @MainActor
    private func intendNow(on daemon: DaemonService, provisional: ProvisionalTab?,
                           defaultCreate: (@MainActor () async throws -> SurfaceID)?) -> Pending {
        let provisional = provisional ?? ProvisionalTab(), transaction = ClientTransactionID.generate(), store = daemon.store
        store.intend(.createTab(pane: pane, provisional: provisional.browser(url: url, engine: engine, profile: profile, title: title), after: after),
                     transaction: transaction)
        return Pending(tab: provisional.id, surface: provisional.surface, defaultCreate: defaultCreate, run: { create, handOver in
            let surface: SurfaceID
            do { surface = try await create() } catch {
                store.rejectIntent(transaction)
                throw error
            }
            // The records hold the daemon's tab once the store applied what came before the reply.
            let sequence = await daemon.connection?.eventSequence()
            await store.applied(through: sequence)
            let cancelled = store.creations.wasCancelled(transaction)
            ProvisionalTab.created(transaction, surface: surface, in: store)
            if !cancelled, store.tab(surface: surface) != nil { handOver(surface) }
            if let sequence { store.noteSettled(transaction, at: sequence) } else { store.noteSettledAtNextSnapshot(transaction) }
            if cancelled { throw NewBrowserTabCancelled() }
            return surface
        }, reject: {
            store.rejectIntent(transaction)
        })
    }
}

/// An optimistic new browser tab the person closed before the daemon made it (CancelledCreation).
public struct NewBrowserTabCancelled: Error, CustomStringConvertible {
    public var description: String { "the tab closed before the daemon made it" }
}
