public import Foundation

/// What the supervisor pushes to the client.
public nonisolated enum AppsTransportEvent: Sendable, Hashable {
    case availability(AppsAvailability)
    /// `apps-changed {revision}`: the install mirror moved; list again.
    /// `app`: the one app whose files a local reload changed (`transaction: local-reload`): its
    /// open web panes reload in place.
    case changed(revision: UInt64?, app: String? = nil)
    /// `apps-scene {mount_id, ops, reset?}`. `reset` (the supervisor
    /// restarted the app host and re-mounted, after a crash or a grant
    /// change) means: drop the mount's tree and apply `ops` to an empty one.
    case scene(mountID: String, ops: [AppSceneOp], reset: Bool = false)
    /// `apps-mount-failed {mount_id, reason}`.
    case mountFailed(mountID: String, reason: String)
    /// `apps-host {app, state, reason?}`.
    case host(app: String, state: AppHostState, reason: String?)
    /// `apps-reload-failed {app, reason}`: a saved script of `app` did not load; its open views keep
    /// the last script that did.
    case reloadFailed(app: String, reason: String)
    /// `apps-log {app, level, message, ts_ms}` (after `apps-logs` with follow).
    case log(app: String, level: String, message: String, date: Date?)
    /// `apps-widgets-changed {revision, place}`: the person's widget layout of `place` changed (on
    /// any client); read it again.
    case widgetsChanged(revision: UInt64?, place: String?)
    /// `apps-widget-health {mount_id, stale, reason?, retry_ms?}`: a widget's render threw (`stale`;
    /// the supervisor mounts it again after `retry_ms`) or answered again (not stale).
    case widgetHealth(mountID: String, stale: Bool, reason: String?, retryMilliseconds: Double?)
}

/// The app supervisor as the feature module sees it (capability `apps-v1`,
/// plans/cmux-next/app-platform.md section 13.2). The App implements it over
/// the daemon client; tests use a fake (Tests/CmuxNextAppsTests). Every
/// call is asynchronous with a deadline set by the implementation; none
/// blocks the main actor.
@MainActor
public protocol AppsTransport: AnyObject {
    var availability: AppsAvailability { get }
    /// Set by the client before `start()`; events arrive on the main actor in order.
    var onEvent: ((AppsTransportEvent) -> Void)? { get set }
    /// Begins following the daemon (availability events from here on).
    func start()
    func list() async throws(AppsTransportError) -> AppsListReply
    /// Visible Session Info app sections (`cmux.apps.panels.list`).
    func sessionInfoPanels() async throws(AppsTransportError) -> [AppSessionInfoPanel]
    /// The composer's extension slash commands and mention providers (`apps.composer.list`).
    func composerPlaces() async throws(AppsTransportError) -> AppJSON
    /// The extension mention items that match a query (`apps.composer.mentions {query, prefix?, limit?}`).
    func composerMentions(_ args: AppJSON) async throws(AppsTransportError) -> AppJSON
    /// One read-only App Store op (`apps-store {op}`, no arguments), the reply as the daemon wrote it.
    func storeCall(_ op: String) async throws(AppsTransportError) -> AppJSON
    /// One App Store op with arguments (`apps-store {op, args}`), the reply as the daemon wrote it.
    func storeCall(_ op: String, args: AppJSON) async throws(AppsTransportError) -> AppJSON
    /// One App Store op with arguments and the caller's origin (`apps-store {op, args, origin}`): the
    /// widget ops (`apps.widgets.*`). `user` goes out as `user` only on a connection the daemon
    /// verified as the cmux app.
    func storeCall(_ op: String, args: AppJSON, origin: AppOrigin) async throws(AppsTransportError) -> AppJSON
    /// `apps-set`; returns the app's record after the commit.
    func set(app: String, change: AppChange, origin: AppOrigin, idempotencyKey: String) async throws(AppsTransportError) -> AppRecord
    func mount(app: String, interface: String, mountID: String, context: AppJSON) async throws(AppsTransportError)
    /// A mount with the asker's origin: an overlay (`context.surface = overlay`) needs `user`,
    /// which the transport sends only on the connection the daemon verified as the cmux app.
    func mount(app: String, interface: String, mountID: String, context: AppJSON, origin: AppOrigin) async throws(AppsTransportError)
    /// Sent whenever a connection exists, also while the client shows the
    /// supervisor as unavailable (a policy turned apps off).
    func unmount(mountID: String) async throws(AppsTransportError)
    /// A user event on a mounted node (origin `user`: the supervisor mints the gesture token).
    func dispatch(mountID: String, node: String, event: String, payload: AppJSON) async throws(AppsTransportError)
    /// Runs a catalog op of the app and waits for its result. `origin` is the
    /// caller's; the transport sends `user` only for a user origin on a
    /// connection the daemon verified as the cmux app.
    func run(app: String, op: String, args: AppJSON, origin: AppOrigin, idempotencyKey: String) async throws(AppsTransportError) -> AppJSON
    func logs(app: String, follow: Bool) async throws(AppsTransportError) -> [AppLogLine]
    /// One raw bridge message (`{id, op, params}`) of `app`'s web pane `page` (`apps-page-call`):
    /// the daemon checks it against the app's grant and answers `{id, ok, value | error}`.
    func pageCall(app: String, page: String, message: String) async throws(AppsTransportError) -> AppJSON
    /// Offers a clicked link to the app whose `cmux.opener/1` matches it (`apps-open-link`; the
    /// daemon picks the app). The answer is `{handled, app?, error?}`.
    func openLink(_ url: String, origin: AppOrigin) async throws(AppsTransportError) -> AppJSON
    /// One safe mode op (`apps-safe-mode {op, args, origin}`, docs/cmux-next/extensions/safe-mode.md):
    /// `safe_mode.set {on}` (leaving needs `user` on the verified connection), `safe_mode.launch_began`,
    /// `safe_mode.launch_settled {reason}`. `timeout` bounds the wait (the quit's report); nil is the
    /// control-plane deadline.
    func safeMode(_ op: String, args: AppJSON, origin: AppOrigin, timeout: Duration?) async throws(AppsTransportError) -> AppJSON
    /// `apps.chat_widgets.route`: the daemon's choice of chat widget for a tool call or a widget part,
    /// `{widget: null}` or `{widget: {app, interface, title, symbol?, context}}`.
    func chatWidgetRoute(_ args: AppJSON) async throws(AppsTransportError) -> AppJSON
}

public extension AppsTransport {
    /// The daemon's chat widget route, as a store op (`apps.chat_widgets.route`); a transport that
    /// serves no store ops answers `{}`, which the page reads as no widget.
    func chatWidgetRoute(_ args: AppJSON) async throws(AppsTransportError) -> AppJSON {
        try await storeCall("apps.chat_widgets.route", args: args)
    }
    /// A transport without web panes refuses every page call.
    func pageCall(app: String, page: String, message: String) async throws(AppsTransportError) -> AppJSON {
        // The wire command it lacks, not prose: the page shows the code.
        throw AppsTransportError(code: "operation.unsupported", message: "apps-page-call")
    }
}

extension AppsTransport {
    /// A transport with no safe mode (tests) answers each op with an empty object.
    public func safeMode(_ op: String, args: AppJSON, origin: AppOrigin, timeout: Duration?) async throws(AppsTransportError) -> AppJSON { .object([:]) }

    /// A transport with no supervisor link handlers (tests, previews): cmux opens every link itself.
    public func openLink(_ url: String, origin: AppOrigin) async throws(AppsTransportError) -> AppJSON { ["handled": .bool(false)] }
}

extension AppsTransport {
    /// A transport that sends no origin with a mount (a test fake) mounts as it always did.
    public func mount(app: String, interface: String, mountID: String, context: AppJSON, origin: AppOrigin) async throws(AppsTransportError) {
        try await mount(app: app, interface: interface, mountID: mountID, context: context)
    }

    /// A read with no arguments is a read with an empty argument object.
    public func storeCall(_ op: String) async throws(AppsTransportError) -> AppJSON { try await storeCall(op, args: .object([:])) }

    /// A transport that serves no App Store reads answers each with an empty object.
    public func storeCall(_ op: String, args: AppJSON) async throws(AppsTransportError) -> AppJSON { .object([:]) }

    /// A transport that serves no App Store ops with arguments answers each with an empty object.
    public func storeCall(_ op: String, args: AppJSON, origin: AppOrigin) async throws(AppsTransportError) -> AppJSON { .object([:]) }

    public func sessionInfoPanels() async throws(AppsTransportError) -> [AppSessionInfoPanel] {
        AppSessionInfoPanel.list(try await storeCall("apps.panels.list"))
    }

    /// The agent chat composer's extension places (`apps.composer.list`): the reply as the daemon
    /// wrote it, `{commands, mentions}`.
    public func composerPlaces() async throws(AppsTransportError) -> AppJSON { try await storeCall("apps.composer.list") }

    /// The toolbar band's app items (`apps.toolbar.list`), in the daemon's order.
    public func toolbarItems() async throws(AppsTransportError) -> [AppToolbarContribution] {
        AppToolbarContribution.list(try await storeCall("apps.toolbar.list"))
    }

    /// The installed extensions' `@` items for a query, ranked by the daemon (`apps.composer.mentions`):
    /// `{mentions: [{app, extension, prefix, id, label, detail?, insert}]}`.
    public func composerMentions(_ args: AppJSON) async throws(AppsTransportError) -> AppJSON {
        try await storeCall("apps.composer.mentions", args: args)
    }
}
