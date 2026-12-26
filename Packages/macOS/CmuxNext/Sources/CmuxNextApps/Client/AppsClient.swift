public import Foundation
public import CmuxNextActions
public import Observation
import CmuxNextWakeups

/// Why a change was not sent.
public nonisolated enum AppsClientError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The supervisor is unreachable; nothing queues (OWNERSHIP-PRINCIPLES).
    case unavailable(AppsUnavailableReason)
    case unknownApp(String)
    /// The supervisor refused or the call failed.
    case refused(AppsTransportError)

    public var description: String {
        switch self {
        case .unavailable(let reason): AppsStrings.unavailable(reason)
        case .unknownApp(let id): AppsStrings.unknownApp(id)
        case .refused(let error): error.message
        }
    }
}

/// The client of the app supervisor (`apps-v1`): the install projection
/// (mirror + intent log), scene streams per mount, host states and logs.
/// The only writer of the projection is the supervisor: `apps-list` replies,
/// `apps-set` replies and the lists `apps-changed` triggers. Nothing is
/// written locally, and while the supervisor is unreachable every change
/// is refused at once.
@MainActor
@Observable
public final class AppsClient {
    public private(set) var availability: AppsAvailability
    public private(set) var projection = AppsProjection()
    /// The last refusal per app, until its next accepted change.
    public private(set) var rejections: [String: String] = [:]
    public private(set) var hostStates: [String: (state: AppHostState, reason: String?)] = [:]
    public private(set) var logs: [String: [AppLogLine]] = [:]
    /// An `apps-list` of the current connection landed: until then no app is
    /// known, and surfaces show why instead of "not installed".
    public private(set) var hasList = false
    /// The toolbar band's app items (`apps.toolbar.list`), listed again on each `apps-changed`; empty
    /// while no app contributes or the supervisor is unreachable (AppsClient+Toolbar.swift).
    public internal(set) var toolbarItems: [AppToolbarContribution] = []
    /// The bundled package directory per app id (``AppPlatformResources/bundledDirectories(using:)``):
    /// where icons and scene images are when the supervisor sent no `bundle_dir`.
    public private(set) var bundledDirectories: [String: URL] = [:]
    @ObservationIgnored let transport: any AppsTransport
    /// The apps' command shortcuts in a registry's binding table (``followKeyBindings(in:)``).
    @ObservationIgnored public internal(set) var keyBindings: AppKeyBindings?
    @ObservationIgnored var mounts: [String: AppMount] = [:]
    @ObservationIgnored private var nextKey = 0
    @ObservationIgnored var nextLog = 1
    @ObservationIgnored var nextMount = 1
    /// Mount, unmount and user events go out one after another, in order.
    @ObservationIgnored var tail: Task<Void, Never>?
    @ObservationIgnored private var listing: Task<Void, Never>?
    @ObservationIgnored var toolbarListing: Task<Void, Never>?
    /// Pages that also hear supervisor events (``observeEvents(owner:_:)``); dropped once their owner is gone.
    @ObservationIgnored private var eventListeners: [(owner: WeakOwner, listener: @MainActor (AppsTransportEvent) -> Void)] = []
    /// The availability epoch the client last connected for (one `connected()` per epoch).
    @ObservationIgnored private var connectedEpoch: Int?
    /// Apps whose log is followed (followed again after a reconnect).
    @ObservationIgnored var followed: Set<String> = []
    @ObservationIgnored let keyPrefix = UUID().uuidString.prefix(8).lowercased()
    /// This app launch's safe mode reports (AppsClient+SafeMode.swift): sent once per process.
    @ObservationIgnored var launchReport = LaunchReport.unreported
    @ObservationIgnored let launchSettleTimer = DemandTimer(owner: "SafeModeLaunch.settled")
    /// The extensions' status items (`cmux.status/1`), listed from the first read on: every titlebar
    /// strip and the menu bar item's menu draw them; nothing shows unless an installed app contributes one.
    @ObservationIgnored public private(set) lazy var statusItems: AppStatusItems = {
        let items = AppStatusItems(client: self)
        items.start()
        return items
    }()
    static let logLimit = 500

    public init(transport: any AppsTransport) {
        self.transport = transport
        availability = transport.availability
        transport.onEvent = { [weak self] event in self?.handle(event) }
    }

    /// Starts following the supervisor.
    public func start() {
        transport.start()
        handle(.availability(transport.availability))
    }

    func setLogs(_ app: String, _ lines: [AppLogLine]) { logs[app] = lines }

    /// Visible records (mirror + pending intents), in the owner's order.
    public var apps: [AppRecord] { projection.visible.map(withBundledDirectory) }
    public func app(_ id: String) -> AppRecord? { projection.visible(id).map(withBundledDirectory) }

    /// The app's record as the supervisor lists it now. A mirror without the app lists again first:
    /// a surface asked for right after the supervisor loaded the app (`cmux customize use`, then a
    /// New Tab) can arrive before the `apps-changed` list lands, and a refusal then is final for
    /// that page (it draws cmux's own instead).
    public func listedApp(_ id: String) async -> AppRecord? {
        if let record = app(id) { return record }
        guard availability.isAvailable else { return nil }
        let request = projection.listRequested()
        guard let reply = try? await transport.list() else { return app(id) }
        projection.applyList(reply.apps, revision: reply.revision, request: request)
        hasList = true
        return app(id)
    }

    /// Hears every supervisor event after the client handled it, while `owner` lives
    /// (the transport's one callback stays the client's).
    public func observeEvents(owner: AnyObject, _ listener: @escaping @MainActor (AppsTransportEvent) -> Void) {
        eventListeners.append((WeakOwner(object: owner), listener))
    }

    /// The daemon's chat widget for a tool call or a widget part (`apps.chat_widgets.route`).
    public func chatWidgetRoute(_ args: AppJSON) async throws(AppsClientError) -> AppJSON {
        if case .unavailable(let reason) = availability { throw .unavailable(reason) }
        do throws(AppsTransportError) { return try await transport.chatWidgetRoute(args) }
        catch { throw .refused(error) }
    }

    public func sessionInfoPanels() async throws(AppsClientError) -> [AppSessionInfoPanel] {
        if case .unavailable(let reason) = availability { throw .unavailable(reason) }
        do throws(AppsTransportError) { return try await transport.sessionInfoPanels() }
        catch { throw .refused(error) }
    }

    /// The composer's extension places, as the daemon answers them (`apps.composer.list`).
    public func composerPlaces() async throws(AppsClientError) -> AppJSON {
        if case .unavailable(let reason) = availability { throw .unavailable(reason) }
        do throws(AppsTransportError) { return try await transport.composerPlaces() }
        catch { throw .refused(error) }
    }

    /// The installed extensions' `@` items for `{query, prefix?, limit?}`, as the daemon ranks them
    /// (`apps.composer.mentions`).
    public func composerMentions(_ args: AppJSON) async throws(AppsClientError) -> AppJSON {
        if case .unavailable(let reason) = availability { throw .unavailable(reason) }
        do throws(AppsTransportError) { return try await transport.composerMentions(args) }
        catch { throw .refused(error) }
    }

    /// Adds bundled package directories (loaded once off the main actor at
    /// launch); a directory already known for an app stays.
    public func useBundledDirectories(_ directories: [String: URL]) {
        bundledDirectories.merge(directories) { current, _ in current }
    }

    /// Where `app`'s bundle files are: the supervisor's `bundle_dir`, else the bundled package.
    public func bundleDirectory(for app: String) -> URL? {
        self.app(app)?.bundleDirectory ?? bundledDirectories[app]
    }

    private func withBundledDirectory(_ record: AppRecord) -> AppRecord {
        guard record.bundleDirectory == nil, let directory = bundledDirectories[record.id] else { return record }
        var record = record
        record.bundleDirectory = directory
        return record
    }
    public var isAvailable: Bool { availability.isAvailable }
    public var unavailableReason: AppsUnavailableReason? {
        if case .unavailable(let reason) = availability { reason } else { nil }
    }
    /// The apps are known: the supervisor answers and its list landed.
    public var isListed: Bool { isAvailable && hasList }

    // MARK: Changes

    /// Sends one `apps-set`. The change shows at once (pending intent) and
    /// leaves the log on the reply; a refusal returns the app to the mirror
    /// and records the reason in `rejections`.
    public func set(_ app: String, _ change: AppChange, origin: AppOrigin) async throws(AppsClientError) {
        if case .unavailable(let reason) = availability { throw .unavailable(reason) }
        guard projection.visible(app) != nil else { throw .unknownApp(app) }
        nextKey += 1
        let intent = AppIntent(id: "\(keyPrefix)-\(nextKey)", app: app, change: change, origin: origin)
        projection.enqueue(intent)
        try await send(intent)
    }

    private func send(_ intent: AppIntent) async throws(AppsClientError) {
        do throws(AppsTransportError) {
            let record = try await transport.set(app: intent.app, change: intent.change, origin: intent.origin, idempotencyKey: intent.id)
            projection.confirm(intent.id, record: record)
            if rejections[intent.app] != nil { rejections[intent.app] = nil }
        } catch where error.connectionLost {
            // Sent, then the connection dropped: nothing queues. The intent
            // leaves; the next connection lists again and shows whatever the
            // supervisor committed.
            projection.reject(intent.id)
            throw .unavailable(unavailableReason ?? .notConnected)
        } catch {
            projection.reject(intent.id)
            rejections[intent.app] = error.message
            // The owner may have committed something else meanwhile; list again.
            refresh()
            throw .refused(error)
        }
    }

    /// A key no other call of this client used (an App Store op's `idempotency_key`).
    func nextIdempotencyKey() -> String {
        nextKey += 1
        return "\(keyPrefix)-\(nextKey)"
    }

    public func install(_ app: String) async throws(AppsClientError) { try await set(app, .install(true), origin: .user) }
    public func remove(_ app: String) async throws(AppsClientError) { try await set(app, .install(false), origin: .user) }

    /// Runs a catalog op of an app (palette, menus, CLI) with the caller's origin.
    public func run(app: String, op: String, args: AppJSON = .object([:]), origin: AppOrigin) async throws(AppsClientError) -> AppJSON {
        if case .unavailable(let reason) = availability { throw .unavailable(reason) }
        nextKey += 1
        do throws(AppsTransportError) {
            return try await transport.run(app: app, op: op, args: args, origin: origin, idempotencyKey: "\(keyPrefix)-\(nextKey)")
        } catch {
            throw .refused(error)
        }
    }

    /// Starts a palette or keyboard app command and converts transport errors
    /// into the action work that the registry reports to the person.
    @MainActor public func runAsAction(app: AppRecord, command: AppRecord.Command, arguments: AppJSON = .object([:]), origin: AppOrigin) -> ActionWork {
        Task {
            do throws(AppsClientError) {
                _ = try await run(app: app.id, op: command.op, args: arguments, origin: origin)
                return nil
            } catch {
                return ActionWorkFailure(error.description)
            }
        }
    }

    // MARK: Supervisor events

    func handle(_ event: AppsTransportEvent) {
        switch event {
        case .availability(let next):
            availability = next
            if case .available(let epoch) = next {
                guard connectedEpoch != epoch else { return }
                connectedEpoch = epoch
                connected()
            } else {
                connectedEpoch = nil
                disconnected()
            }
        case .changed:
            refresh()
        case let .scene(mountID, ops, reset):
            guard let model = mounts[mountID]?.model else { return }
            if reset { model.reset() }
            model.apply(ops)
        case let .mountFailed(mountID, reason):
            mounts[mountID]?.model.status = .failed(reason)
        case let .host(app, state, reason):
            hostStates[app] = (state, reason)
        case let .reloadFailed(app, reason):
            // The supervisor kept the app's host: a drawn view keeps its scene and says the save was not taken.
            for mount in mounts.values where mount.appID == app && mount.model.status == .ready {
                mount.model.reloadFailure = reason
            }
        case let .log(app, level, message, date):
            appendLog(app, level: level, message: message, date: date)
        case .widgetsChanged:
            // Each widget area showing the place reads it again (the New Tab page through
            // AppsPanelsPageProvider, the sidebar through `observeEvents`).
            break
        case let .widgetHealth(mountID, stale, reason, _):
            // Let it crash: the tile keeps its last scene, marked stale until a render answers again.
            mounts[mountID]?.model.staleReason = stale ? (reason ?? AppsStrings.mountFailed) : nil
        }
        eventListeners.removeAll { $0.owner.object == nil }
        for entry in eventListeners { entry.listener(event) }
    }

    /// Lists again (the reply replaces the mirror unless a newer one landed).
    public func refresh() {
        guard availability.isAvailable else { return }
        let request = projection.listRequested()
        listing?.cancel()
        listing = Task { [weak self, transport] in
            guard let reply = try? await transport.list(), !Task.isCancelled else { return }
            self?.projection.applyList(reply.apps, revision: reply.revision, request: request)
            self?.hasList = true
            self?.remountListedFailures()
        }
        refreshToolbar()
    }

    private func connected() {
        // A restarted supervisor may count revisions from scratch.
        projection.newConnection()
        hostStates.removeAll()
        // Before any mount on the chain: a crash loop (or the held key) turns safe mode on first.
        sendPendingLaunch()
        refresh()
        remountAll()
        for app in followed { followLogs(app) }
    }

    private func disconnected() {
        listing?.cancel()
        toolbarListing?.cancel()
        toolbarItems = []
        hasList = false
        let reason = AppsStrings.unavailable(unavailableReason ?? .notConnected)
        for mount in mounts.values { mount.model.status = .disconnected(reason) }
    }

}

private struct WeakOwner {
    weak var object: AnyObject?
}
