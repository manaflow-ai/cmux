public import CmuxNextCompat
public import Foundation
public import Observation
import CmuxNextWakeups
import os

/// The signed-in user's devices as this app sees them: who is online, who
/// shares Mac Screen, permissions, relays, requests waiting for an answer,
/// approved sessions' tickets and the audit log. It registers this device
/// when started (on sign-in), keeps the User DO socket open, and refetches
/// whatever a push says changed. Intents call the hub and refetch; the UI
/// reads the properties.
@MainActor @Observable
public final class DeviceHub {
    public enum Status: Sendable, Equatable {
        /// Not started (signed out, or the hub is not configured).
        case idle
        case starting
        /// This device is registered.
        case ready
        case failed(String)
    }

    public private(set) var status: Status = .idle
    public private(set) var connection: DeviceHubSocket.State = .disconnected
    public private(set) var me: HubMe?
    public private(set) var devices: [HubDevice] = [] {
        // A read that changed only `lastSeenAt` (most of them) changes nothing derived: no work on the main actor.
        didSet { if !HubDevice.sameIgnoringLastSeen(devices, oldValue) { updateDerived() } }
    }
    /// Each device's name by id, kept with ``devices``: a tab title reads one name in O(1), never a scan of the
    /// device list per tab (hq#22524: `MacScreenPages.deviceName` hung the main thread titling every tab).
    public internal(set) var deviceNames: [String: String] = [:]
    /// A device-list read succeeded since sign-in. `ready` only means this device is registered: the list
    /// comes after the socket connects, so an empty `devices` before it says nothing (ask-6a79af928f).
    public private(set) var devicesListed = false
    /// Why the last device-list read failed; nil once a read succeeds.
    public private(set) var devicesListError: DeviceHubError?
    /// Socket states and device-list reads, so a quiet Your Devices can be read from the log (ask-6a79af928f).
    @ObservationIgnored private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "device-hub")
    /// Verified Mac destinations for native screen actions (online state by lowercased id): written only when it
    /// changes (``updateMacScreenDerived()``), so a list read that changed only `lastSeenAt` wakes no sidebar pass.
    public internal(set) var macScreenAvailability: [String: Bool] = [:]
    /// Whether this device shares its Mac Screen (``thisDevice``'s `macScreenShared`), kept like ``macScreenAvailability``.
    public internal(set) var sharesMacScreen = false
    /// Permissions by host id (`GET /v1/permissions?host=`); this device's are fetched on every refresh.
    public internal(set) var permissions: [String: [HubPermission]] = [:]
    public private(set) var relays: [HubRelay] = []
    /// The account's "My agents can turn screen sharing and control on my machines" (`GET /v1/settings`):
    /// off until read, and off again on sign-out.
    public private(set) var agentsMayShare = false
    /// The opened relay secrets this device holds, by relay id: what the Keychain
    /// holds, loaded off the main actor by ``refreshRelays()`` (a Keychain read can
    /// take seconds), and kept in step by ``saveRelay(id:name:urls:secret:enabled:priority:)``
    /// and ``deleteRelay(_:)``. Views read this, never the store.
    private var openedSecrets: [String: RelaySecret] = [:]
    /// Requests to this device (as host) that wait for ``decide(_:decision:scope:)``.
    public private(set) var pendingRequests: [SessionRequest] = []
    /// Approved sessions' tickets by session id, until the session is denied, revoked or ends.
    public private(set) var tickets: [String: SessionTicket] = [:]
    /// Newest first, as last fetched by ``refreshAudit(limit:)``.
    public private(set) var audit: [AuditEntry] = []
    public private(set) var lastError: DeviceHubError?
    /// Counts the pushes that changed something (every type but `pong`), so
    /// a view can follow what the hub has no push for (the audit log).
    public private(set) var pushCount = 0

    /// Session pushes (`session.*`) in the order they arrive, for the Mac Screen layer:
    /// a ticket starts signaling; a revocation or end closes the peer connection at once.
    @ObservationIgnored public var onSessionPush: ((DeviceHubPush) -> Void)?
    /// The name this device registers with.
    @ObservationIgnored public var deviceName: String
    /// What kind of device this is (PROTOCOL.md, Device kind: `macbook`, `mac-mini`), sent with each
    /// registration; nil sends none and the hub keeps what it has. Set it before ``start()``, or
    /// with ``reportKind(_:)`` once the daemon says it.
    @ObservationIgnored public var deviceKind: String?
    /// The kind the last successful registration sent.
    @ObservationIgnored private var registeredKind: String?
    /// One worker coalesces kind updates; stop and restart cancel and join it before resetting the client.
    @ObservationIgnored private var kindTask: Task<Void, Never>?

    @ObservationIgnored public let client: DeviceHubClient
    @ObservationIgnored let socket: DeviceHubSocket
    /// The relay secret store (the Keychain): every call off the main actor, one at a time.
    @ObservationIgnored let vault: RelaySecretVault
    @ObservationIgnored let platform: DevicePlatform
    /// What registration names this Mac and this install by (``DeviceIdentity/machineKey``, the bundle id); nil omits it.
    @ObservationIgnored let machineKey: String?
    @ObservationIgnored let appId: String?
    @ObservationIgnored let now: @Sendable () -> Date
    /// Makes a new identity when the hub refuses this one (`device_removed`, `device_key_mismatch`).
    @ObservationIgnored let renewIdentity: (@Sendable () throws -> DeviceIdentity)?
    /// False when another process owns this device: the acpmux daemon's share host registers it
    /// (with its join's settings) and holds its sign-in, so this hub neither registers it
    /// (``start()``) nor signs it out (``signOut(ending:reason:)``). Set before ``start()``.
    @ObservationIgnored public var ownsDevice = true
    @ObservationIgnored private var socketTask: Task<Void, Never>?
    /// Reads the device list on its own after registering, so Your Devices never waits on the socket alone,
    /// and again after any failed read until one lands (a push has no backlog: its failed read is not sent twice).
    @ObservationIgnored private var listTask: Task<Void, Never>?
    /// How long one device-list read may take before Your Devices says why it has no list (`.failed`) and reads again.
    @ObservationIgnored public var listDeadline: Duration = .seconds(20)
    /// The pause before a failed device-list read is tried again.
    @ObservationIgnored public var listRetryDelay: Duration = .seconds(10)
    /// Relays this device saved that no listing has shown yet (kept from pruning).
    @ObservationIgnored var savedNotListed: Set<String> = []
    /// Bumped by start and stop: an answer from an older run is dropped.
    @ObservationIgnored private(set) var generation = 0
    /// The token of the newest device list read that landed: a prune for an older list is dropped, and so is an
    /// older read that lands after a newer one (`generation`: start and stop).
    @ObservationIgnored var listedRead = 0
    /// Device list reads started: each takes the next token before it waits, so reads that land out of order are told apart.
    @ObservationIgnored private var listReadsStarted = 0
    /// Tests only: runs after a permission prune's walk, before its result is written (a read landing meanwhile).
    @ObservationIgnored var afterPermissionWalk: (@MainActor () async -> Void)?

    public init(client: DeviceHubClient, socket: DeviceHubSocket? = nil, secrets: any RelaySecretStore, deviceName: String,
                platform: DevicePlatform = .macos, machineKey: String? = nil, appId: String? = nil,
                renewIdentity: (@Sendable () throws -> DeviceIdentity)? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.socket = socket ?? DeviceHubSocket(connector: URLSessionDeviceHubConnector(client: client))
        vault = RelaySecretVault(store: secrets)
        self.deviceName = deviceName
        self.platform = platform
        self.machineKey = machineKey
        self.appId = appId
        self.renewIdentity = renewIdentity
        self.now = now
        // An assignment in `init` runs no `didSet`: the derived state starts from the list as it is.
        updateDerived()
    }

    /// The app's hub: its Secure Enclave identity under `<bundleIdentifier>.device-hub`
    /// (loaded off the main thread, renewed when the hub refuses it), relay secrets
    /// in the same Keychain service, and `tokens` for the account (CloudAuth's access token), in `buildSpace`.
    public static func forApp(baseURL: URL, bundleIdentifier: String, deviceName: String,
                              tokens: any DeviceHubAccountTokenProvider, loginKeychain: LoginKeychain,
                              buildSpace: DeviceHubBuildSpace = .nightly) async throws -> DeviceHub {
        let identity = try await loadIdentity { try DeviceIdentity.forApp(bundleIdentifier: bundleIdentifier, loginKeychain: loginKeychain) }
        return DeviceHub(client: DeviceHubClient(baseURL: baseURL, identity: identity, tokens: tokens, buildSpace: buildSpace),
                         secrets: KeychainRelaySecretStore(bundleIdentifier: bundleIdentifier, loginKeychain: loginKeychain), deviceName: deviceName,
                         machineKey: DeviceIdentity.machineKey, appId: bundleIdentifier,
                         renewIdentity: { try DeviceIdentity.renew(bundleIdentifier: bundleIdentifier, loginKeychain: loginKeychain) })
    }

    /// Runs `load` off the main thread: the file Keychain and Secure Enclave
    /// calls behind an identity took 8-20 s on some Macs (H7).
    nonisolated static func loadIdentity(_ load: @escaping @Sendable () throws -> DeviceIdentity) async throws -> DeviceIdentity {
        try await Task.detached(priority: .userInitiated) { try load() }.value
    }

    public var identity: DeviceIdentity { client.identity }
    public var thisDevice: HubDevice? { devices.first { $0.id == identity.id } }

    /// The user's other devices, one per physical device (``DeviceList``): this Mac's other builds and
    /// a Mac's stale records are not listed again (Leo, 2026-11-16: the same Mac listed two and three times).
    public var otherDevices: [HubDevice] { otherDevices(excludingCloud: nil) }

    /// Omit an entire machine when one of its screen registrations belongs to Cloud.
    /// Keep the hub records intact for connections made through the Cloud picker.
    public func otherDevices(excludingCloud ids: Set<String>?) -> [HubDevice] {
        let byID = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return deviceList.others.compactMap { machine in
            if let ids, machine.ids.contains(where: { ids.contains($0) || byID[$0]?.kind == "cloud" }) { return nil }
            return byID[machine.id]
        }
    }

    /// Every hub record of the device `id` lists as (``otherDevices``), `id` first; just `id` when unknown.
    public func recordIDs(of id: String) -> [String] {
        deviceList.others.first { $0.ids.contains(id) }?.ids ?? [id]
    }

    /// ``DeviceList`` of ``devices``, asked of Rust again only when the records or this identity change.
    var deviceList: DeviceList {
        let key = DeviceListKey(thisID: identity.id, name: deviceName, devices: devices)
        if let cached = deviceListCache, cached.key == key { return cached.list }
        let list = DeviceList.make(thisID: identity.id, thisName: deviceName, platform: platform,
                                   thisMachineID: thisDevice?.machineId, devices: devices)
        deviceListCache = (key, list)
        return list
    }

    struct DeviceListKey: Equatable { var thisID: String, name: String, devices: [HubDevice] }
    @ObservationIgnored private var deviceListCache: (key: DeviceListKey, list: DeviceList)?

    /// What `viewer` may do on `host`'s screen; `full` when no permission is stored (the hub's default
    /// for the account's own devices, PROTOCOL.md).
    public func scope(host: String, viewer: String) -> DeviceScope {
        permissions[host]?.first { $0.viewerId == viewer }?.scope ?? .full
    }

    // MARK: Device kind

    /// This Mac's kind became known (its daemon's `identify` said it after the hub started): it
    /// registers again with it once registered, so the other devices draw what it is. A nil or
    /// unchanged kind does nothing. Returns the registration it started, if any.
    @discardableResult
    public func reportKind(_ kind: String?) -> Task<Void, Never>? {
        guard let kind, kind != deviceKind else { return nil }
        deviceKind = kind
        // Still starting: the start sends it once its own registration is done.
        guard status == .ready, kind != registeredKind else { return nil }
        return sendKind()
    }

    /// Serial registrations with the latest ``deviceKind``; a failure leaves it for the next start.
    @discardableResult
    private func sendKind() -> Task<Void, Never> {
        guard ownsDevice else { return Task {} }
        if let kindTask { return kindTask }
        let run = generation
        let task = Task { [weak self] in // task-owner: stop/start cancel and join kindTask
            guard let self else { return }
            defer { kindTask = nil }
            // wakeup-allow: each iteration awaits URLSession registration; success drains the pending kind,
            // repeating only for a newer report received during that await. Failure, cancellation or restart ends it.
            while !Task.isCancelled, run == generation, status == .ready, ownsDevice,
                  let kind = deviceKind, kind != registeredKind {
                guard (try? await client.registerDevice(name: deviceName, platform: platform, kind: kind,
                                                        machineKey: machineKey, appId: appId)) != nil else { return }
                guard !Task.isCancelled, run == generation else { return }
                registeredKind = kind
            }
        }
        kindTask = task
        return task
    }

    #if DEBUG
    /// A fixture hub's device list (``fixture(devices:)``): ready, with these devices, never started.
    func showFixture(_ list: [HubDevice]) {
        devices = list
        status = .ready
        isFixture = true
    }

    /// Made by ``fixture(devices:)``: it talks to no server.
    @ObservationIgnored public private(set) var isFixture = false
    #endif

    // MARK: Lifecycle

    /// Signed in: registers this device, then keeps the socket open (each
    /// connect refetches everything, so nothing missed while away is lost).
    public func start() async {
        _ = stopSocket()
        generation += 1
        let run = generation
        status = .starting
        let previousKind = kindTask
        previousKind?.cancel()
        await previousKind?.value
        guard run == generation else { return }
        let kind = deviceKind
        devicesListError = nil
        var registered: HubDevice?
        do {
            do {
                if ownsDevice { registered = try await client.registerDevice(name: deviceName, platform: platform, kind: kind, machineKey: machineKey, appId: appId) }
            } catch let error as DeviceHubError where (error.code == .deviceRemoved || error.code == .deviceKeyMismatch) && renewIdentity != nil {
                // This id was removed (or holds another key): register as a new device, once.
                guard run == generation, let renewIdentity else { return }
                let fresh: DeviceIdentity
                do { fresh = try await Self.loadIdentity(renewIdentity) } catch { throw DeviceHubError.identity("\(error)") }
                guard run == generation else { return }
                client.setIdentity(fresh)
                updateMacScreenDerived() // this device's record is another one now
                registered = try await client.registerDevice(name: deviceName, platform: platform, kind: kind, machineKey: machineKey, appId: appId)
            }
            guard run == generation else { return }
            registeredKind = kind
            // The hub's own answer for this device: This Mac draws from it before the list arrives (the sharing
            // toggle's answer replaces this record the same way). It is not a list read, so `devicesListed` stays false.
            if let registered, !devices.contains(where: { $0.id == registered.id }) { replace(registered) }
            status = .ready
            // The daemon said this Mac's kind while that registration was in flight.
            if deviceKind != registeredKind { sendKind() }
        } catch {
            guard run == generation else { return }
            fail(error)
            status = .failed(lastError?.description ?? "\(error)")
            return
        }
        listTask?.cancel()
        listTask = Task { [weak self] in await self?.readListUntilRead(run: run, waitFirst: false) } // task-owner: stopSocket cancels it
        let socket = self.socket, hub = WeakHub(hub: self)
        socketTask = Task {
            await socket.run { event in
                await hub.hub?.handle(event)
            }
        }
        // The list over HTTP now, not only once the socket connects: a socket that never connects
        // left This Mac undrawn and the page at "Loading your devices…" (CMUX-13, as the shared hub does).
        await refreshDevices()
    }

    /// Signed out: closes the socket and forgets the account and every record.
    public func stop() {
        let (client, socket, kind) = resetForStop()
        Task(priority: .utility) {
            await socket?.value
            await kind?.value
            await client.signOut()
        } // task-owner: a one-shot reset of the client's cached session
    }

    /// Stops this hub and joins the client's cached account reset. Protected
    /// capture cleanup uses this instead of `stop()` so no actor hop can write
    /// after the keychain namespace has been verified absent.
    public func stopAndWait() async {
        let (client, socket, kind) = resetForStop()
        await socket?.value
        await kind?.value
        await vault.awaitIdle()
        await client.signOut()
    }

    /// Closes the relay vault for a protected capture. This is intentionally
    /// separate from ordinary stop/restart so normal hubs remain reusable.
    public func freezeForCapture() async {
        await vault.freezeForCapture()
    }

    @discardableResult
    private func resetForStop() -> (client: DeviceHubClient, socket: Task<Void, Never>?, kind: Task<Void, Never>?) {
        let client = self.client
        generation += 1
        let socket = stopSocket()
        let kind = kindTask
        kind?.cancel()
        status = .idle
        connection = .disconnected
        me = nil
        devices = []
        devicesListed = false
        devicesListError = nil
        permissions = [:]
        relays = []
        agentsMayShare = false
        openedSecrets = [:]
        pendingRequests = []
        tickets = [:]
        audit = []
        lastError = nil
        pushCount = 0
        return (client, socket, kind)
    }

    @discardableResult
    private func stopSocket() -> Task<Void, Never>? {
        listTask?.cancel()
        listTask = nil
        let task = socketTask
        task?.cancel()
        socketTask = nil
        return task
    }

    // MARK: Pushes

    func handle(_ event: DeviceHubSocket.Event) async {
        switch event {
        case let .state(state):
            connection = state
            logger.info("device hub socket: \(String(describing: state), privacy: .public)")
            if state == .connected {
                // Back on the hub: whatever changed while away (a relaunched host's history) is read again.
                pushCount += 1
                await refreshAll()
            }
            if state == .removed { status = .failed("this device was removed") }
        case let .push(push):
            await handle(push)
        }
    }

    func handle(_ push: DeviceHubPush) async {
        if push != .pong { pushCount += 1 }
        switch push {
        case .devicesChanged:
            await refreshDevices()
        case let .permissionsChanged(host):
            await refreshPermissions(host: host ?? identity.id)
        case .relaysChanged:
            await refreshRelays()
        case .settingsChanged:
            await refreshSettings()
        case let .sessionRequest(request):
            if !pendingRequests.contains(where: { $0.id == request.id }) { pendingRequests.append(request) }
            onSessionPush?(push)
        case let .sessionTicket(ticket):
            pendingRequests.removeAll { $0.id == ticket.sessionId }
            tickets[ticket.sessionId] = ticket
            onSessionPush?(push)
        case let .sessionDenied(id), let .sessionRevoked(id, _), let .sessionEnded(id, _, _):
            pendingRequests.removeAll { $0.id == id }
            if tickets[id] != nil { tickets[id] = nil }
            onSessionPush?(push)
        case .pong, .unknown:
            break
        }
    }

    // MARK: Refresh

    /// Everything again (a reconnect, Settings › Devices › Refresh): pushes have no
    /// backlog, so nothing read before is trusted. That includes this device's access
    /// to every other device, read from each host's permission list.
    public func refreshAll() async {
        await refreshMe()
        await refreshDevices()
        for host in permissionHosts { await refreshPermissions(host: host) }
        await refreshRelays()
        await refreshSettings()
    }

    /// The account's settings again (a push said they changed, a reconnect).
    /// A hub that cannot answer (an older one, no route) reads as off and is no error: the
    /// permission defaults to off, and off is how every path behaved before it existed.
    public func refreshSettings() async {
        let run = generation
        let settings = try? await client.accountSettings()
        guard run == generation else { return }
        agentsMayShare = settings?.agentsMayShare ?? false
    }

    /// The hosts whose permission lists a refresh reads: this device's own, then every
    /// other listed device that shares Mac Screen or whose list was read before.
    var permissionHosts: [String] {
        [identity.id] + devices.filter { $0.id != identity.id && ($0.macScreenShared || permissions[$0.id] != nil) }.map(\.id)
    }

    public func refreshMe() async {
        await load { try await $0.me() } into: { hub, value in hub.me = value }
    }

    /// Whether the list on hand may be older than the hub's: never read, or its last read failed.
    var devicesListStale: Bool { !devicesListed || devicesListError != nil }

    /// Reads the list (now, or after one pause when WAITFIRST), and again after each failure, until one read
    /// lands. The socket's connect is not the only way to a list (a socket that never connects left Your
    /// Devices on "Loading" for good), and a failed read that a `devices.changed` push asked for is read
    /// again here: the hub never sends that push twice, so a Mac that signed in meanwhile stayed missing
    /// from an already running app's list until the next push or a relaunch (screen-share-vs run 49225727267).
    private func readListUntilRead(run: Int, waitFirst: Bool) async {
        var backoff = Backoff(initial: listRetryDelay, maximum: max(listRetryDelay, .seconds(60)))
        // The next failed read starts a new retry only once this one is over (retryList).
        defer { if run == generation { listTask = nil } }
        if waitFirst {
            // concurrency-allow: Backoff.wait is an async sleep after a failure, not a blocking wait.
            do { try await backoff.wait(owner: "device-hub.list-retry") } catch { return }
        }
        // wakeup-allow: each failed read awaits Backoff.wait; ends on a landed read, cancel or a new run.
        while !Task.isCancelled, run == generation, devicesListStale {
            await refreshDevices()
            guard devicesListStale, !Task.isCancelled, run == generation else { return }
            // concurrency-allow: Backoff.wait is an async sleep after a failure, not a blocking wait.
            do { try await backoff.wait(owner: "device-hub.list-retry") } catch { return }
        }
    }

    /// A failed read with no retry running starts one (a push, Refresh, a reconnect): the list on
    /// hand is older than the hub's, and no other read would come until the next push.
    private func retryList(run: Int) {
        guard run == generation, listTask == nil else { return }
        listTask = Task { [weak self] in await self?.readListUntilRead(run: run, waitFirst: true) } // task-owner: stopSocket cancels it
    }

    /// `body`, or `DeviceHubError.transport` when it has not answered by `deadline`.
    nonisolated static func within<Value: Sendable>(_ deadline: Duration, what: String,
                                        _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        // concurrency-allow: the losing child is cancelled; URLSession and the sleep both honor cancellation.
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await body() }
            group.addTask {
                // wakeup-allow: one-shot deadline for a device-hub call.
                try await ContinuousClock().sleep(for: deadline)
                throw DeviceHubError.transport("\(what) did not answer in \(deadline.components.seconds) s")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw DeviceHubError.transport("\(what) ended without an answer") }
            return first
        }
    }

    public func refreshDevices() async {
        let run = generation
        listReadsStarted += 1
        let read = listReadsStarted
        do {
            let client = self.client
            let value = try await Self.within(listDeadline, what: "the device list") { try await client.devices() }
            // A read that started before one that already landed has the older list: drop it and its prune.
            guard run == generation, read > listedRead else { return }
            listedRead = read
            // An unchanged list writes nothing: each write wakes every observer of `devices`.
            if devices != value { devices = value }
            if !devicesListed { devicesListed = true }
            if devicesListError != nil { devicesListError = nil }
            let listsThis = value.contains { $0.id == identity.id }
            logger.info("device hub list read: \(value.count, privacy: .public) devices, this device listed: \(listsThis, privacy: .public)")
            await forgetPermissions(notListedIn: value.map(\.id), run: run, read: read)
        } catch {
            guard run == generation else { return }
            fail(error)
            devicesListError = lastError
            logger.error("device hub list read failed: \(self.lastError?.description ?? "\(error)", privacy: .public)")
            retryList(run: run)
        }
    }

    public func refreshPermissions(host: String) async {
        await load { try await $0.permissions(host: host) } into: { hub, value in hub.permissions[host] = value }
    }

    /// Fetches the relays, then (off the main actor) opens and keeps each one's
    /// secret sealed to this device, drops the secrets of relays deleted
    /// elsewhere, and loads the secrets this device holds into memory.
    public func refreshRelays() async {
        let run = generation
        let listed: [HubRelay]
        do { listed = try await client.relays() } catch {
            guard run == generation else { return }
            fail(error)
            return
        }
        guard run == generation else { return }
        relays = listed
        // One this Mac just saved stays until a listing has shown it
        // (a listing fetched before the save would not have it yet).
        savedNotListed.subtract(listed.map(\.id))
        let opened = await vault.sync(listed: listed, keeping: savedNotListed, identity: identity)
        guard run == generation else { return }
        // A save or delete while the vault worked wins: keep the relays listed now, and
        // the ones just saved here with the secret their save put in memory.
        let listedNow = Set(relays.map(\.id))
        var held = opened.filter { listedNow.contains($0.key) }
        for id in savedNotListed { held[id] = openedSecrets[id] ?? opened[id] }
        openedSecrets = held
    }

    public func refreshAudit(limit: Int = 100) async {
        // This device's History: sessions where it is the viewer or the host.
        let device = identity.id
        await load { try await $0.audit(limit: limit, device: device) } into: { hub, value in hub.audit = value }
    }

    private func load<Value: Sendable>(_ fetch: @Sendable (DeviceHubClient) async throws -> Value,
                                       into apply: (DeviceHub, Value) -> Void) async {
        let run = generation
        do {
            let value = try await fetch(client)
            guard run == generation else { return }
            apply(self, value)
        } catch {
            guard run == generation else { return }
            fail(error)
        }
    }

    func fail(_ error: any Error) {
        lastError = (error as? DeviceHubError) ?? .transport("\(error)")
    }

    // MARK: Intents

    /// Turns this device's Mac Screen sharing on or off.
    public func setMacScreenShared(_ shared: Bool) async throws {
        let device = try await perform { try await $0.setMacScreenShared(shared) }
        replace(device)
    }

    /// Turns this device's Mac Screen sharing on or off for an owner's agent under the account's
    /// standing permission; the hub's audit row names the agent session and its device.
    public func setMacScreenShared(_ shared: Bool, agent: HubAgentActor) async throws {
        let device = try await perform { try await $0.setMacScreenShared(shared, agent: agent) }
        replace(device)
    }

    /// "My agents can turn screen sharing and control on my machines": a person's change only (a
    /// Settings click or the app's confirm dialog), with this app's full hub session.
    public func setAgentsMayShare(_ on: Bool) async throws {
        let settings = try await perform { try await $0.setAgentsMayShare(on) }
        agentsMayShare = settings.agentsMayShare
    }

    public func setPermission(host: String, viewer: String, scope: DeviceScope) async throws {
        _ = try await perform { try await $0.setPermission(host: host, viewer: viewer, scope: scope) }
        await refreshPermissions(host: host)
    }

    /// From this device as viewer: asks `host` for a session.
    public func requestSession(host: String, scope: SessionScope) async throws -> HubSession {
        try await perform { try await $0.requestSession(host: host, scope: scope) }
    }

    /// From this device as viewer: a fresh viewer ticket for an approved or live session.
    public func reattachSession(_ id: String) async throws -> SessionTicket {
        try await perform { try await $0.reattachSession(id) }
    }

    /// From this device as host: answers a request.
    public func decide(_ request: SessionRequest, decision: SessionDecision, scope: SessionScope) async throws {
        _ = try await perform { try await $0.decide(session: request.id, decision: decision, scope: scope) }
        pendingRequests.removeAll { $0.id == request.id }
        if decision == .always { await refreshPermissions(host: identity.id) }
    }

    /// Sign-out: the hub ends this device's sessions (`signed_out`) and closes its socket. Then ``stop()``.
    public func signOutDevice() async throws {
        try await perform { try await $0.signOutDevice() }
        tickets = [:]
    }

    /// This app signs out: a device it owns is signed out (``signOutDevice()``); when that fails, or
    /// another process owns the device (``ownsDevice``: its shares go on under the join), only `ids`,
    /// this app's own sessions, end with `reason`. Then ``stopAndWait()``.
    public func signOut(ending ids: Set<String>, reason: String) async {
        if ownsDevice, (try? await signOutDevice()) != nil { return }
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask { try? await self.endSession(id, reason: reason) }
            }
        }
    }

    public func endSession(_ id: String, reason: String) async throws {
        try await perform { try await $0.endSession(id, reason: reason) }
        if tickets[id] != nil { tickets[id] = nil }
    }

    /// Fresh cmux relay credentials for a session (paid plan; else empty).
    public func sessionICE(_ id: String) async throws -> [DeviceHubICEServer] {
        try await perform { try await $0.sessionICE(id) }
    }

    public func removeDevice(_ id: String) async throws {
        try await perform { try await $0.removeDevice(id) }
        devices.removeAll { $0.id == id }
        forgetPermissions(of: id) // the hub deleted every permission that names it; so does this device
    }

    public func rename(_ id: String, name: String) async throws {
        let device = try await perform { try await $0.renameDevice(id, name: name) }
        if id == identity.id { deviceName = name }
        replace(device)
    }

    /// Creates (no `id`) or replaces a relay. The secret is sealed to every
    /// device the hub lists now, this one included, and kept here too.
    @discardableResult
    public func saveRelay(id: String? = nil, name: String, urls: [String], secret: RelaySecret, enabled: Bool = true,
                          priority: Int = 0) async throws -> HubRelay {
        let run = generation
        let id = id ?? UUID().uuidString.lowercased()
        savedNotListed.insert(id)
        let current = try await perform { try await $0.devices() }
        guard run == generation else { throw DeviceHubError.transport("device hub stopped") }
        devices = current
        devicesListed = true
        devicesListError = nil
        let sealed: [String: String]
        do { sealed = try RelaySealing.seal(secret, relayID: id, for: current) } catch {
            throw DeviceHubError.identity("sealing the relay secret: \(error)")
        }
        let update = RelayUpdate(id: id, name: name, urls: urls, authMode: secret.authMode, sealed: sealed, enabled: enabled, priority: priority)
        let relay = try await perform { try await $0.putRelay(update) }
        guard run == generation else { throw DeviceHubError.transport("device hub stopped") }
        openedSecrets[id] = secret
        await vault.save(secret, relayID: id)
        guard run == generation else { throw DeviceHubError.transport("device hub stopped") }
        await refreshRelays()
        return relay
    }

    public func deleteRelay(_ id: String) async throws {
        let run = generation
        try await perform { try await $0.deleteRelay(id) }
        guard run == generation else { throw DeviceHubError.transport("device hub stopped") }
        savedNotListed.remove(id)
        if openedSecrets[id] != nil { openedSecrets[id] = nil }
        relays.removeAll { $0.id == id }
        await vault.remove(relayID: id)
        guard run == generation else { throw DeviceHubError.transport("device hub stopped") }
    }

    /// The opened secret of a relay, when this device has it. From memory: views
    /// read it on every change, and the Keychain behind it can block for seconds.
    public func relaySecret(_ relayID: String) -> RelaySecret? {
        openedSecrets[relayID]
    }

    /// The ICE servers for a session: the ticket's cmux relay (if any), then
    /// the user's enabled relays this device can open, lowest priority first,
    /// shared-secret ones with credentials minted now.
    public func iceServers(for ticket: SessionTicket? = nil) -> [DeviceHubICEServer] {
        let name = thisDevice?.name ?? deviceName
        let mine = relays.filter(\.enabled).sorted { ($0.priority, $0.name) < ($1.priority, $1.name) }.compactMap { relay in
            openedSecrets[relay.id].map { RelaySealing.iceServer(relay, secret: $0, deviceName: name, deviceID: identity.id, now: now()) }
        }
        return (ticket?.ice ?? []) + mine
    }

    private func replace(_ device: HubDevice) {
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device } else { devices.append(device) }
    }

    @discardableResult
    private func perform<Value: Sendable>(_ body: @Sendable (DeviceHubClient) async throws -> Value) async throws -> Value {
        do { return try await body(client) } catch {
            fail(error)
            throw lastError ?? .transport("\(error)")
        }
    }
}

/// The socket task's handle on the hub, which must not keep it alive.
private struct WeakHub: Sendable {
    weak var hub: DeviceHub?
}
