public import Foundation

/// Convenience wrappers for the commands the GUI issues. Durable workspace
/// mutations get a fresh `mutation_id` per call; pass an explicit
/// `MutationIdentity` to the request types when retrying one logical change.
extension DaemonConnection {
    /// Stable frontend identity for the exactly-once ledger.
    public static let origin = "cmux-next"

    /// A fresh mutation identity, or one derived from the running action's
    /// idempotency key (`DaemonCommandScope`), so a retried action replays.
    public func mutation() -> MutationIdentity {
        guard let derived = DaemonCommandScope.current?.nextMutationID() else { return MutationIdentity(origin: Self.origin) }
        return MutationIdentity(origin: Self.origin, mutationID: derived)
    }

    public func listWorkspaces() async throws -> DaemonTree {
        try await request(ListWorkspacesRequest())
    }

    // Workspaces

    @discardableResult
    public func createWorkspace(name: String? = nil, key: WorkspaceKey = .generate()) async throws -> WorkspaceMutationResult {
        try await request(CreateWorkspaceRequest(name: name, key: key, mutation: mutation()))
    }

    @discardableResult
    public func renameWorkspace(_ key: WorkspaceKey, to name: String, source: WorkspaceNameSource? = nil,
                                expectedNameRevision: UInt64? = nil, release: Bool = false) async throws -> WorkspaceMutationResult {
        if source == .auto {
            guard identity?.supports(DaemonCapability.workspaceNameSource.rawValue) == true else {
                throw DaemonError.missingCapabilities([DaemonCapability.workspaceNameSource.rawValue])
            }
        }
        let nameMutation: MutationIdentity = {
            guard source == .auto else { return mutation() }
            var identity = mutation()
            identity.expectedGeneration = self.identity?.generation
            return identity
        }()
        return try await request(RenameWorkspaceRequest(workspace: .key(key), name: name, source: source,
                                                        expectedNameRevision: expectedNameRevision, release: release,
                                                        mutation: nameMutation))
    }

    @discardableResult
    public func moveWorkspace(_ key: WorkspaceKey, to index: Int) async throws -> WorkspaceMutationResult {
        try await request(MoveWorkspaceRequest(workspace: .key(key), index: index, mutation: mutation()))
    }

    @discardableResult
    public func setWorkspaceMetadata(_ key: WorkspaceKey, color: FieldUpdate<String> = .unchanged, icon: FieldUpdate<String> = .unchanged,
                                     title: FieldUpdate<String> = .unchanged, pinned: Bool? = nil,
                                     markedUnread: Bool? = nil, keepAwake: Bool? = nil) async throws -> WorkspaceMetadataResult {
        try await request(SetWorkspaceMetadataRequest(workspace: .key(key), color: color, icon: icon, title: title, pinned: pinned,
                                                      markedUnread: markedUnread, keepAwake: keepAwake, mutation: mutation()))
    }

    /// Closes a workspace. `endTerminals` also ends, in the same daemon
    /// commit, each of its terminals not shown elsewhere and not kept; it is
    /// sent only to a daemon with `batch-close-v1` (see `supportsBatchClose`). `reason` goes
    /// with `endTerminals` only. `ifEmpty` closes only a workspace that has
    /// no tab when the close commits (`workspace_not_empty` otherwise); it is
    /// sent only to a daemon with `close-workspace-if-empty-v1` (see
    /// `supportsCloseIfEmpty`), and an older daemon gets the unguarded close.
    @discardableResult
    public func closeWorkspace(_ key: WorkspaceKey, endTerminals: Bool = false,
                               reason: CloseReason? = nil, ifEmpty: Bool = false) async throws -> WorkspaceMutationResult {
        try await request(closeWorkspaceRequest(key, endTerminals: endTerminals, reason: reason, ifEmpty: ifEmpty))
    }

    /// How long a workspace close waits for the daemon's answer before its caller decides it from the store: the
    /// safety net for a daemon that keeps its socket open and never answers. Not a deadline for a busy daemon.
    public static let closeReplyBound: Duration = .seconds(60)

    /// ``closeWorkspace(_:endTerminals:reason:ifEmpty:)`` answered by the daemon: its reply or refusal, the connection's
    /// end (``LineTransport`` fails every pending request on close), or `bound` (``closeReplyBound``) with no answer
    /// (`DaemonError.timedOut`), never the client request deadline (2 s then, 30 s since #35075). A busy daemon still
    /// commits a close it answers late (a
    /// batch of 50 under load took 11.7 s), so a close that gave up on the 2 s clock called a closed workspace refused:
    /// its row came back, "The workspace could not be closed." showed, and Undo missed it. Sent once: a close waiting on
    /// a slow daemon adds no re-sends to its load.
    @discardableResult
    public func closeWorkspaceAwaitingReply(_ key: WorkspaceKey, endTerminals: Bool = false, reason: CloseReason? = nil,
                                            ifEmpty: Bool = false, within bound: Duration) async throws -> WorkspaceMutationResult {
        try await request(closeWorkspaceRequest(key, endTerminals: endTerminals, reason: reason, ifEmpty: ifEmpty), timeout: bound)
    }

    private func closeWorkspaceRequest(_ key: WorkspaceKey, endTerminals: Bool, reason: CloseReason?, ifEmpty: Bool) -> CloseWorkspaceRequest {
        CloseWorkspaceRequest(workspace: .key(key), endTerminals: endTerminals, reason: endTerminals ? reason : nil,
                              ifEmpty: ifEmpty && supportsCloseIfEmpty, mutation: mutation())
    }

    /// Whether this daemon takes `if_empty` on `close-workspace`.
    public var supportsCloseIfEmpty: Bool { identity?.supports(DaemonCapability.closeWorkspaceIfEmpty.rawValue) == true }

    /// Whether this daemon closes many tabs, and the terminals they end, in
    /// one commit (`close-tabs`, `end_terminals`).
    public var supportsBatchClose: Bool { identity?.supports(DaemonCapability.batchClose.rawValue) == true }

    /// Closes `surfaces` in one daemon commit (`batch-close-v1`). With
    /// `endTerminals`, each terminal whose tabs all close ends too, unless kept.
    @discardableResult
    public func closeTabs(_ surfaces: [SurfaceID], endTerminals: Bool = true,
                          transaction: ClientTransactionID? = nil, reason: CloseReason? = nil) async throws -> CloseTabsResult {
        try await requestNew(CloseTabsRequest(surfaces: surfaces, endTerminals: endTerminals, transaction: transaction,
                                              mutation: mutation(), reason: reason))
    }

    // Terminals, tabs, panes, columns, screens

    /// `env` for a new terminal: the caller's, else the configured allowlist
    /// provider's when the daemon supports `terminal-env-v1`.
    func terminalEnvironment(_ explicit: [String: String]?) async -> [String: String]? {
        if let explicit { return explicit }
        guard identity?.supports(DaemonCapability.terminalEnv.rawValue) == true, let provider = configuration.terminalEnvironment else {
            return nil
        }
        let env = await provider()
        return env.isEmpty ? nil : env
    }

    /// Spawns a terminal in a workspace; creates its first screen/pane when
    /// empty. Its reserved id and workspace are named in `env`
    /// (`CMUX_SURFACE_ID`, `CMUX_WORKSPACE_ID`) with `terminal-env-v1`.
    /// `keep` (`terminal-reap-v1`) keeps it after its last tab closes.
    @discardableResult
    public func createTerminal(in key: WorkspaceKey, cwd: String? = nil, argv: [String]? = nil, name: String? = nil,
                               size: CellSize? = nil, env: [String: String]? = nil, keep: Bool? = nil) async throws -> CreateTerminalResult {
        try await request(createTerminalRequest(in: key, cwd: cwd, argv: argv, name: name, size: size, env: env, keep: keep))
    }

    /// One `create-terminal` for workspace `key`: a new terminal id and mutation identity, so the
    /// request sent again replays the terminal instead of starting a second one.
    func createTerminalRequest(in key: WorkspaceKey, cwd: String?, argv: [String]? = nil, name: String? = nil,
                               size: CellSize? = nil, env: [String: String]? = nil, keep: Bool? = nil) async -> CreateTerminalRequest {
        let terminal = TerminalID.generate()
        var env = await terminalEnvironment(env)
        if identity?.supports(DaemonCapability.terminalEnv.rawValue) == true {
            env = (env ?? [:]).merging(Self.placementEnvironment(workspace: key, terminal: terminal)) { _, placement in placement }
        }
        let keep = identity?.supports(DaemonCapability.terminalReap.rawValue) == true ? keep : nil
        return CreateTerminalRequest(workspace: .key(key), argv: argv, cwd: cwd, name: name, size: size,
                                     terminalID: terminal, env: env, keep: keep, mutation: mutation())
    }

    /// New terminal tab in `pane` (the daemon's focused pane when nil).
    ///
    /// With `terminal-placement-env-v1` the tab carries its client-chosen terminal id (the Ctrl-` stand-in's), and the
    /// request waits for its reply or the connection's end, never for a client deadline: cmux-tui runs a connection's
    /// requests in order and makes the tab however late it answers, and it does not replay a `new-tab` sent again. A
    /// deadline here took the stand-in back while the daemon still made the tab (P0 2026-10-30: behind a slow
    /// `new-conversation-tab`, Ctrl-` made no terminal and its keys went to the old one; principled-audit R5).
    @discardableResult
    public func newTab(in pane: PaneID?, options: SpawnOptions = SpawnOptions()) async throws -> SurfaceCreated {
        var options = options
        if pane == nil || identity?.supports(DaemonCapability.tabCreatePlace.rawValue) != true {
            options.place = nil
            options.transaction = nil
        }
        if supportsPlacementEnv {
            let options = await placed(options)
            return Self.created(try await requestAwaitingStart(NewTabRequest(pane: pane, options: options)), options: options)
        }
        if let pane, let placed = try await spawnPlacedByMove(options, into: .tab(pane)) { return placed }
        options = served(options)
        options.env = await terminalEnvironment(options.env)
        return try await request(NewTabRequest(pane: pane, options: options))
    }

    /// Splits `pane` with a new terminal. With `tab`, moves that existing tab
    /// into the new pane instead (`move-tab-to-split`: the right or bottom edge, the left or top one with `before`)
    /// and returns it; `options` then do not apply. `before` puts the new pane
    /// before `pane` on the split axis (`split-before-v1`; callers check the
    /// capability, a daemon without it refuses the field).
    @discardableResult
    public func split(_ pane: PaneID, direction: SplitDirection, before: Bool = false, movingTab tab: SurfaceID? = nil,
                      options: SpawnOptions = SpawnOptions()) async throws -> SurfaceCreated {
        if let tab {
            // `before` puts the moved tab's pane on the near edge, as it does a new pane (#38602 review F2).
            let edge: PaneEdge = direction == .right ? (before ? .left : .right) : (before ? .top : .bottom)
            let moved = try await moveTabToSplit(tab, pane: pane, edge: edge)
            return SurfaceCreated(surface: moved.surface ?? tab)
        }
        if supportsPlacementEnv {
            let options = await placed(options)
            // The client-minted terminal id keys the split: a late start is waited for, not taken back.
            return Self.created(try await requestPaneCreation(SplitRequest(pane: pane, direction: direction, options: options, before: before)),
                                options: options)
        }
        // The move lands the tab on the right or bottom edge only, so a before split skips it (#38602 review F1).
        if !before, let placed = try await spawnPlacedByMove(options, into: .split(pane, direction)) { return placed }
        var options = served(options)
        options.env = await terminalEnvironment(options.env)
        return try await request(SplitRequest(pane: pane, direction: direction, options: options, before: before))
    }

    /// New pane in `pane`'s column. `cwd`, `env`, and `keep` reach the
    /// daemon only with `terminal-placement-env-v1`.
    @discardableResult
    public func newPaneInColumn(of pane: PaneID, options: SpawnOptions = SpawnOptions()) async throws -> SurfaceCreated {
        guard supportsPlacementEnv else { return try await request(NewPaneRequest(pane: pane, options: served(options))) }
        let options = await placed(options)
        return Self.created(try await requestPaneCreation(NewPaneRequest(pane: pane, options: options)), options: options)
    }

    /// New scrolling column right of `pane`'s. `cwd`, `env`, and `keep`
    /// reach the daemon only with `terminal-placement-env-v1`.
    @discardableResult
    public func newColumn(rightOf pane: PaneID, width: Double? = nil, options: SpawnOptions = SpawnOptions()) async throws -> SurfaceCreated {
        try await newColumn(beside: pane, left: false, width: width, options: options)
    }

    /// New scrolling column beside `pane`'s: before it when `left` (`column-left-v1`, New
    /// Column Left), else after it.
    @discardableResult
    public func newColumn(beside pane: PaneID, left: Bool, width: Double? = nil, options: SpawnOptions = SpawnOptions()) async throws -> SurfaceCreated {
        guard supportsPlacementEnv else {
            return try await request(NewColumnRequest(pane: pane, width: width, left: left, options: served(options)))
        }
        let options = await placed(options)
        return Self.created(try await requestPaneCreation(NewColumnRequest(pane: pane, width: width, left: left, options: options)), options: options)
    }

    @discardableResult
    public func newScreen(in workspace: WorkspaceHandle?, size: CellSize? = nil) async throws -> SurfaceCreated {
        try await request(NewScreenRequest(workspace: workspace, size: size))
    }

    public func closeTab(_ surface: SurfaceID) async throws { _ = try await request(CloseTabRequest(surface: surface)) }
    public func closePane(_ pane: PaneID, endTerminals: Bool = false) async throws {
        _ = try await request(ClosePaneRequest(pane: pane, endTerminals: endTerminals))
    }
    public func closeScreen(_ screen: ScreenID, endTerminals: Bool = false) async throws {
        _ = try await request(CloseScreenRequest(screen: screen, endTerminals: endTerminals))
    }

    public func closeTerminal(_ terminal: TerminalID, incarnation: TerminalIncarnation? = nil) async throws {
        _ = try await request(CloseTerminalRequest(terminalID: terminal, terminalIncarnation: incarnation, mutation: mutation()))
    }

    /// Needs `tab-metadata-v1`; a daemon without it (a Cloud image's build)
    /// gets `missingCapabilities` and no request.
    @discardableResult
    public func setTabPinned(_ surface: SurfaceID, _ pinned: Bool) async throws -> SetTabPinnedRequest.Response {
        guard identity?.supports(DaemonCapability.tabMetadata.rawValue) == true else {
            throw DaemonError.missingCapabilities([DaemonCapability.tabMetadata.rawValue])
        }
        return try await request(SetTabPinnedRequest(surface: surface, pinned: pinned))
    }

    /// App-rendered browser tab (`frontend-browser-tabs-v1`); `activate: false` keeps the pane's active tab, `after` puts it right after that tab.
    @discardableResult
    /// `split` opens it in a new pane split from `pane` instead (`frontend-browser-tab-split-v1`); a daemon
    /// without that capability gets `missingCapabilities` and no request, never a tab in `pane`.
    public func newFrontendBrowserTab(url: String, engine: BrowserEngine, in pane: PaneID?, title: String? = nil, profileID: String? = nil,
                                      activate: Bool? = nil, after: SurfaceID? = nil, place: TabPlace? = nil,
                                      transaction: ClientTransactionID? = nil,
                                      split: ConversationTabSplit? = nil) async throws -> NewFrontendBrowserTabRequest.Response {
        if split != nil, identity?.supports(DaemonCapability.frontendBrowserTabSplit.rawValue) != true {
            throw DaemonError.missingCapabilities([DaemonCapability.frontendBrowserTabSplit.rawValue])
        }
        let sendsPlace = pane != nil && split == nil && identity?.supports(DaemonCapability.tabCreatePlace.rawValue) == true
        let sentPlace = sendsPlace ? place : nil
        let sentTransaction = sendsPlace ? transaction : nil
        return try await NewFrontendBrowserTabRequest(url: url, engine: engine, pane: pane, title: title, profileID: profileID,
                                                      activate: activate, after: sentPlace == nil ? after : nil,
                                                      place: sentPlace, transaction: sentTransaction, split: split).send(on: self)
    }

    /// App-rendered browser tab in workspace `workspace` itself (`frontend-browser-tab-workspace-v1`): in its pane, or in a
    /// first pane the daemon makes when it has none, so no terminal hosts it. A daemon without the capability gets
    /// `missingCapabilities` and no request.
    @discardableResult
    public func newFrontendBrowserTab(_ request: NewFrontendBrowserTabRequest, inWorkspace workspace: WorkspaceHandle) async throws -> NewFrontendBrowserTabRequest.Response {
        guard identity?.supports(DaemonCapability.frontendBrowserTabWorkspace.rawValue) == true else {
            throw DaemonError.missingCapabilities([DaemonCapability.frontendBrowserTabWorkspace.rawValue])
        }
        var request = request
        (request.pane, request.workspace, request.place, request.transaction) = (nil, workspace, nil, nil)
        return try await request.send(on: self)
    }

    @discardableResult
    public func updateFrontendBrowserTab(_ surface: SurfaceID, url: String? = nil, title: String? = nil,
                                         faviconURL: FieldUpdate<String> = .unchanged) async throws -> UpdateFrontendBrowserTabRequest.Response {
        try await request(UpdateFrontendBrowserTabRequest(surface: surface, url: url, title: title, faviconURL: faviconURL))
    }

    /// Moves a frontend browser tab to browser profile `profileID` in place (`frontend-browser-tab-profile-v1`).
    @discardableResult
    public func setFrontendBrowserTabProfile(_ surface: SurfaceID, profileID: String) async throws -> SetFrontendBrowserTabProfileRequest.Response {
        try await request(SetFrontendBrowserTabProfileRequest(surface: surface, profileID: profileID))
    }

    public func renameTab(_ surface: SurfaceID, to name: String) async throws { _ = try await request(RenameTabRequest(surface: surface, name: name)) }
    public func renamePane(_ pane: PaneID, to name: String) async throws { _ = try await request(RenamePaneRequest(pane: pane, name: name)) }
    public func renameScreen(_ screen: ScreenID, to name: String) async throws { _ = try await request(RenameScreenRequest(screen: screen, name: name)) }

    // Layout

    public func setSplitRatio(_ split: SplitID, ratio: Double, transaction: UInt64? = nil) async throws {
        _ = try await request(SetSplitRatioRequest(split: split, ratio: ratio, transaction: transaction))
    }

    /// `set-divider-visible`: needs `split-divider-visibility-v1`; a daemon without it gets
    /// `missingCapabilities` and no request.
    public func setDividerVisible(_ split: SplitID, visible: Bool) async throws {
        guard identity?.supports(DaemonCapability.splitDividerVisibility.rawValue) == true else {
            throw DaemonError.missingCapabilities([DaemonCapability.splitDividerVisibility.rawValue])
        }
        _ = try await request(SetDividerVisibleRequest(split: split, visible: visible))
    }

    public func setColumnWidth(of pane: PaneID, width: Double, transaction: UInt64? = nil) async throws {
        _ = try await request(SetColumnWidthRequest(pane: pane, width: width, transaction: transaction))
    }

    /// `set-column-dock` for the column holding `pane`; nil unpins it.
    public func setColumnDock(of pane: PaneID, dock: DockSnapshot?, transaction: UInt64? = nil) async throws {
        _ = try await request(SetColumnDockRequest(pane: pane, dock: dock, transaction: transaction))
    }

    public func swapPane(_ pane: PaneID, with target: SwapTarget) async throws {
        _ = try await request(SwapPaneRequest(pane: pane, target: target))
    }

    @discardableResult
    public func zoomPane(_ pane: PaneID?, mode: ZoomPaneRequest.Mode = .toggle) async throws -> ZoomPaneRequest.Response {
        try await request(ZoomPaneRequest(pane: pane, mode: mode))
    }

    @discardableResult
    public func undoLayout(pane: PaneID, confirmingRevision revision: UInt64? = nil) async throws -> UndoLayoutRequest.Response {
        try await request(UndoLayoutRequest(pane: pane, revision: revision, confirmClose: revision == nil ? nil : true))
    }

    // Input and sizing on the control connection (views use TerminalAttachment)

    /// - Parameter expectForeground: write only while this executable is still the terminal's
    ///   foreground (`send-expect-foreground-v1`); an older daemon ignores it.
    public func send(_ surface: SurfaceID, text: String? = nil, bytes: Data? = nil, paste: Bool = false,
                     expectForeground: String? = nil) async throws {
        _ = try await request(SendInputRequest(surface: surface, text: text, bytes: bytes, paste: paste ? true : nil,
                                               expectForeground: expectForeground))
    }

    /// `surface`'s process, read for something the person did not ask for (the close question, the quit facts, the
    /// transfer list), within `timeout`; nil when it did not answer, and for a stand-in tab, which has no process yet and
    /// is never asked (``TerminalProcessInfoRequest/init(reading:)``: no "still opening" refusal for a read).
    public func readProcessInfo(_ surface: SurfaceID, timeout: Duration) async -> TerminalProcessInfoRequest.Response? {
        guard let read = TerminalProcessInfoRequest(reading: surface) else { return nil }
        return try? await request(read, timeout: timeout)
    }

    /// Pastes `text`, then Return, into `surface` only while a program other than its shell runs in the
    /// foreground. The check and both writes go over this connection back to back, and each write names
    /// the program the check saw, so a daemon with `send-expect-foreground-v1` refuses it once that
    /// program has exited. A bare shell fails with ``DaemonError/command(cmd:message:code:details:retryable:)``
    /// code `foreground.shell` and nothing is written.
    public func typeToForegroundProgram(_ surface: SurfaceID, text: String) async throws {
        let process = try await request(TerminalProcessInfoRequest(surface: surface), timeout: .seconds(1))
        guard process.runningProgram != nil, let program = process.foregroundExecutable else {
            throw DaemonError.command(cmd: SendInputRequest.command, message: "only a shell runs in the foreground",
                                      code: "foreground.shell")
        }
        try await send(surface, text: text, paste: true, expectForeground: program)
        try await send(surface, text: "\r", expectForeground: program)
    }

    /// Input by host terminal id, also for a terminal still being created
    /// (`terminal-input-while-creating-v1`). True when the daemon queued it.
    @discardableResult
    public func sendTerminalInput(_ terminalID: String, bytes: Data) async throws -> Bool {
        try await request(SendTerminalInputRequest(terminalID: terminalID, bytes: bytes)).queued == true
    }

    public func sendKeys(_ surface: SurfaceID, _ keys: [String]) async throws {
        _ = try await request(SendKeyRequest(surface: surface, keys: keys))
    }

    public func setDefaultColors(fg: String?, bg: String?, cursor: String?) async throws {
        _ = try await request(SetDefaultColorsRequest(fg: fg, bg: bg, cursor: cursor))
    }

    // Projections

    public func frontendProjection(subject: String, scope: ProjectionScope = .personal) async throws -> FrontendProjection {
        try await request(GetFrontendProjectionRequest(frontend: Self.origin, scope: scope, subjectKey: subject))
    }

    /// The same read with its own deadline instead of the control-plane default.
    public func frontendProjection(subject: String, scope: ProjectionScope = .personal,
                                   timeout: Duration) async throws -> FrontendProjection {
        try await request(GetFrontendProjectionRequest(frontend: Self.origin, scope: scope, subjectKey: subject), timeout: timeout)
    }

    @discardableResult
    public func putFrontendProjection(subject: String, scope: ProjectionScope = .personal, schemaVersion: UInt32,
                                      projection: JSONValue, expectedRevision: UInt64? = nil) async throws -> FrontendProjection {
        try await request(PutFrontendProjectionRequest(
            frontend: Self.origin, scope: scope, subjectKey: subject, schemaVersion: schemaVersion,
            projection: projection, expectedProjectionRevision: expectedRevision, mutation: mutation()))
    }

    // Agents and notifications

    public func agents() async throws -> [AgentStatus] {
        try await request(ListAgentsRequest()).agents
    }

    @discardableResult
    /// Posts a notification. `source` (`notification-source-v1`: `cli`,
    /// `terminal`, `agent`, `daemon`) reaches daemons that serve it.
    public func notify(title: String, body: String = "", level: NotificationLevel = .info, surface: SurfaceID? = nil,
                       source: String? = nil) async throws -> NotificationID {
        let source = identity?.supports(DaemonCapability.notificationSource.rawValue) == true ? source : nil
        return try await request(NotifyRequest(title: title, body: body, level: level, surface: surface, source: source))
            .notification
    }

    /// Clears a tab's unread marker without selecting it (`notification-ack-v1`).
    @discardableResult
    public func acknowledgeNotifications(of surface: SurfaceID) async throws -> AckTabNotificationsRequest.Response {
        try await requestNew(AckTabNotificationsRequest(surface: surface))
    }

    /// ``acknowledgeNotifications(of:)`` on the transport `stamp` names only (``DaemonStore/liveTreeStamp()``):
    /// `surface` is that connection's number, so on any other transport it fails as not connected and goes again.
    public func acknowledgeNotifications(of surface: SurfaceID, on stamp: DaemonControlStamp) async throws
        -> AckTabNotificationsRequest.Response {
        guard stamp.sourceID == eventSourceID else { throw DaemonError.notConnected }
        return try await request(AckTabNotificationsRequest(surface: surface), timeout: configuration.requestTimeout, on: stamp.serial)
    }

    public func notificationLedger(limit: Int? = nil) async throws -> [ListNotificationsRequest.Entry] {
        try await requestNew(ListNotificationsRequest(limit: limit)).notifications
    }

    /// Records what the app did with a notice's banner (`shown` or `suppressed`, and why), which
    /// `list-notifications` returns as the row's `delivery` (`notification-ack-v1`).
    public func recordNotificationDelivery(_ notification: NotificationID, desktop: String, reason: String?) async throws {
        _ = try await requestNew(RecordNotificationDeliveryRequest(notification: notification, desktop: desktop, reason: reason))
    }

    /// Hands the session off (the daemon exits). With `endTerminals`
    /// (`terminal-reap-v1`) it first ends every terminal and waits for their
    /// hosts, so no PTY outlives it; returns the ended count then.
    ///
    /// The end-terminals form runs on its own short-lived socket, for two
    /// reasons. Callers (test teardown) must `close()` this connection
    /// first: otherwise the daemon's exit reads as EOF and the reconnect
    /// runs `server ensure`, starting a fresh daemon that outlives them. And
    /// it takes seconds (each host is awaited), longer than the control
    /// request deadline. (The subscribed socket itself is safe: during a
    /// pending handoff the daemon answers a pipelined request, such as a
    /// store resync, with an error. d1aa608 and older closed the socket
    /// instead, losing the shutdown reply.)
    @discardableResult
    public func shutdownDaemon(endTerminals: Bool = false, keepLayout: Bool = false) async throws -> ShutdownDaemonRequest.Response {
        guard let identity else { throw DaemonError.notConnected }
        guard endTerminals else {
            return try await request(ShutdownDaemonRequest(pid: identity.pid, generation: identity.generation))
        }
        guard identity.supports(DaemonCapability.terminalReap.rawValue) else {
            throw DaemonError.missingCapabilities([DaemonCapability.terminalReap.rawValue])
        }
        guard let endpoint else { throw DaemonError.notConnected }
        let transport = try LineTransport(path: endpoint.socketPath, bridge: endpoint.bridge)
        transport.start(onEvent: { _, _, _ in }, onClose: { _ in })
        defer { transport.close() }
        let request = ShutdownDaemonRequest(pid: identity.pid, generation: identity.generation, endTerminals: true,
                                            keepLayout: keepLayout ? true : nil)
        return try await Self.perform(request, on: transport, timeout: Self.endTerminalsTimeout)
    }

    /// Quit's end choices (`SessionEnding.run`): ends every terminal and
    /// stops the daemon; End Everything first closes every workspace but
    /// Home. Returns every step that failed.
    public func endSessionsAndStop(deletingWorkspaces: Bool = false, keepingLayout: Bool = false) async -> EndedSessions {
        await SessionEnding.run(on: self, deletingWorkspaces: deletingWorkspaces, keepingLayout: keepingLayout)
    }

    /// Deadline for `shutdown-daemon end_terminals`, which awaits every host.
    public static let endTerminalsTimeout: Duration = .seconds(60)
}
