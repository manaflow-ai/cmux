public import CmuxNextBrowser
import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextDaemonService
public import CmuxNextRemoteLocalhost
public import CmuxNextSettings
import CryptoKit
public import Foundation
import Observation
import os

/// Remote localhost for browser tabs: decides each tab's route and store,
/// owns the in-process proxy and one forwarding connection per machine.
/// Nothing starts until a tab of a remote machine needs it.
@MainActor
public final class RemoteLocalhostService {
    let machines: any RemoteLocalhostMachines
    let proxy = RemoteLocalhostProxy()
    private(set) lazy var hostOpens = HostURLOpens(localhost: self) // a remote program's BROWSER (HostURLOpens.swift)
    /// Machines reached through a proxy of this Mac that another process runs for them, by machine id
    /// (``setProxyMachine(_:name:port:username:password:)``): a Cloud v2 chat's machine. No daemon of the app holds them.
    private(set) var proxyMachines: [String: (name: String, opener: CloudProxyLoopbackOpener, everyHost: Bool)] = [:]
    var cloudEgress: [String: CloudBrowserEgress]? // each Cloud browser machine's egress switch, read on first use (+CloudEgress)
    private var clients: [ObjectIdentifier: LoopbackForwardClient] = [:]
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote-localhost")
    /// cmux.json `browser.remoteLocalhost*`, live.
    public var setting: RemoteLocalhostSetting = .fallback
    @ObservationIgnored private var observation: Task<Void, Never>?

    /// DEBUG builds: `CMUX_NEXT_REMOTE_LOCALHOST_DEBUG_SOCKET` names a second
    /// cmux-tui socket whose machine the tabs of this Mac use, so the
    /// Chromium path can be verified with a second local daemon. Nil in
    /// release builds.
    private let debugSocket: String?

    public init(machines: any RemoteLocalhostMachines, environment: [String: String] = ProcessInfo.processInfo.environment,
                defaults: UserDefaults = .standard) {
        self.machines = machines
        self.defaults = defaults
        #if DEBUG
        debugSocket = environment["CMUX_NEXT_REMOTE_LOCALHOST_DEBUG_SOCKET"].flatMap { $0.isEmpty ? nil : $0 }
        #else
        debugSocket = nil
        #endif
        for entry in defaults.stringArray(forKey: Self.boundDefaultsKey) ?? [] {
            let parts = entry.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, boundTabs[parts[0]] == nil else { continue }
            boundTabs[parts[0]] = SignInBinding(machine: parts[1].isEmpty ? nil : parts[1], callback: parts.count == 3 ? .restored : nil)
            boundOrder.append(parts[0])
        }
    }

    private static let debugMachineName = "debug-remote"

    public func follow(_ settings: SettingsController) {
        observation?.cancel()
        observation = Task { [weak self] in
            for await value in ObservationStream({ settings.snapshot.remoteLocalhost }) {
                self?.setting = value
            }
        }
    }

    // MARK: Routing

    /// The route of `tab` for `engine`. A page cannot influence it: it
    /// depends only on which daemon holds the tab, the settings and the
    /// daemon's capabilities.
    /// An old Open Desktop page (`url` names its Cloud machine, ``desktopMachine(url:)``) in a
    /// tab of this Mac's daemon routes to that machine, never to this Mac. In a remote tree's tab
    /// the same address is that machine's own loopback: a remote tree never reaches another
    /// machine through this Mac's tunnel.
    public func route(for tab: TabModel, engine: BrowserEngineKind, url: URL? = nil,
                      known: (daemon: DaemonService, workspace: String?)? = nil) -> RemoteLocalhostRoute {
        if let binding = self.binding(of: tab, daemon: known?.daemon) {
            return binding.machine.map { boundRoute($0, engine: engine) } ?? .thisMac
        }
        let daemon = known?.daemon ?? machines.daemon(forTab: tab)
        if let machine = Self.desktopMachine(url: url, tabIsLocal: daemon.isLocal) {
            let name = machines.cloudMachineBadge(machine: machine) ?? machine
            return engine == .cef ? .machine(name) : .thisMacInstead(name, .webKit)
        }
        if let known { return route(daemon: daemon, workspace: known.workspace, engine: engine) }
        let workspace = daemon.store.pane(containing: tab.surface).flatMap { daemon.store.workspace(containing: $0.handle) }
        return route(daemon: daemon, workspace: workspace?.id, engine: engine)
    }

    /// The route of a tab of `daemon`'s workspace `workspace` for `engine`
    /// (also before the tab exists, for its notice).
    public func route(daemon: DaemonService, workspace: String?, engine: BrowserEngineKind) -> RemoteLocalhostRoute {
        if daemon.isLocal, debugSocket != nil {
            return engine == .cef ? .machine(Self.debugMachineName) : .thisMacInstead(Self.debugMachineName, .webKit)
        }
        guard !daemon.isLocal else { return .thisMac }
        let name = machineName(of: daemon)
        guard isEnabled(workspace: workspace) else { return .thisMacInstead(name, .turnedOff) }
        guard daemon.supports(DaemonCapability.loopbackForward.rawValue) else { return .thisMacInstead(name, .updateMachine) }
        guard engine == .cef else { return .thisMacInstead(name, .webKit) }
        return .machine(name)
    }

    /// Whether workspace `id` uses its machine's localhost: the person's
    /// own choice (personal state, `workspace.setRemoteLocalhost`) first,
    /// then cmux.json `browser.remoteLocalhost*`.
    public func isEnabled(workspace id: String?) -> Bool {
        if let id, let address = machines.personalAddress(ofWorkspace: id),
           let choice = machines.local.store.personal.choices(session: address.session, key: address.key)?.remoteLocalhost {
            return choice
        }
        return setting.isEnabled(workspace: id)
    }

    /// `base` with the store and navigation guard for `tab` showing `url`:
    /// a loopback URL of a remote machine gets the derived store (its
    /// requests go through the proxy); any other URL of a remote tab keeps
    /// the profile's store and may not navigate to loopback, so this Mac's
    /// localhost is never reached silently. Nil when the proxy failed to
    /// start (the caller shows the failure instead of loading).
    public func configuration(for tab: TabModel, url: URL?, base: BrowserTabConfiguration) async -> BrowserTabConfiguration? {
        var configuration = base
        // A bound Cloud browser page follows its URL's egress plan. Local-egress pages use
        // the user's local profile, while Cloud-egress pages stay in the isolated derived store.
        if let bound = boundTabs[tab.id]?.machine, proxyMachines[bound] != nil {
            return await boundConfiguration(forProxyMachine: bound, url: url, base: configuration)
        }
        let route = route(for: tab, engine: .cef, url: url)
        if let config = await daemonEgressConfigurationIfNeeded(for: tab, route: route, base: configuration) { return config }
        let plan = storePlan(for: tab, url: url)
        if case .thisMac = route {} else {
            plans[tab.id] = "\(plan) \(url?.host(percentEncoded: false) ?? "-")"
            if plans.count > 256 { plans.removeAll() }
        }
        switch plan {
        case .profile(let guardMode):
            configuration.machineStore = nil
            configuration.navigationGuard = guardMode
            return configuration
        case .derived:
            break
        case .blank:
            return nil
        }
        guard case .machine(let name) = route else { return configuration }
        // A tab bound to a chat's machine (``expectPage(_:machine:)``) reaches that machine, whichever holds it.
        let daemon: DaemonService
        if let bound = boundTabs[tab.id]?.machine, proxyMachines[bound] != nil {
            return await proxiedConfiguration(configuration, machine: bound, url: url)
        }
        if let bound = boundTabs[tab.id]?.machine {
            guard let found = machines.daemon(machine: bound) else { return nil }
            daemon = found
        } else {
            daemon = machines.daemon(forTab: tab)
        }
        // An Open Desktop page has no route into its Cloud machine here: a blank page, never this Mac.
        guard Self.desktopMachine(url: url, tabIsLocal: daemon.isLocal) == nil else { return nil }
        return await derivedConfiguration(configuration, daemon: daemon, name: name)
    }

    func derivedConfiguration(_ base: BrowserTabConfiguration, daemon: DaemonService, name: String) async -> BrowserTabConfiguration? {
        guard let registryID = daemon.isLocal ? debugSocket : daemon.store.registryID else { return nil }
        let key = Self.machineKey(registryID: registryID)
        let opener = DaemonLoopbackOpener(client: daemon.isLocal ? debugClient(registryID) : client(for: daemon))
        let port: UInt16
        do {
            port = try await proxy.listen(for: key, route: .init(machineName: name, opener: opener))
        } catch {
            logger.error("remote-localhost proxy for \(name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        var configuration = base
        configuration.machineStore = BrowserMachineStore(machineKey: key, machineName: name, proxyPort: port)
        configuration.navigationGuard = .loopbackOnly
        return configuration
    }

    /// The store plan of `tab` showing `url`: bound tabs fail closed when unreachable (and
    /// unregistered `cloud-v2:` tabs stay `.blank` across relaunches rather than using the main profile).
    public func storePlan(for tab: TabModel, url: URL?) -> RemoteLocalhostStorePlan {
        let route = route(for: tab, engine: .cef, url: url)
        if let binding = self.binding(of: tab) {
            if let url, LoopbackHost(url: url)?.isLoopback == true, let callback = binding.callback, !callback.allows(url) { return .blank }
            if let machine = binding.machine, machine.hasPrefix(Self.proxyMachinePrefix), proxyMachines[machine] == nil { return .blank }
            if let machine = binding.machine, proxyMachines[machine]?.everyHost == true {
                return RemoteLocalhostStorePlan.plan(cloudEgress: cloudBrowserEgress(machine: machine), url: url)
            }
            if binding.machine == nil, url.flatMap(LoopbackHost.init(url:))?.isLoopback != true { return .profile(.noLoopback) }
            if case .thisMacInstead = route { return url.flatMap(LoopbackHost.init(url:))?.isLoopback == true ? .blank : .profile(.noLoopback) }
        }
        return RemoteLocalhostStorePlan.plan(route: route, url: url)
    }

    // MARK: Chat machine tabs

    /// Pages made for a chat's machine (``expectPage(_:machine:)``) that no tab holds yet.
    private var expectedPages: [ObjectIdentifier: (binding: SignInBinding, until: ContinuousClock.Instant, close: (@MainActor () -> Void)?)] = [:]
    var expectedTabs: [(url: URL, machine: String, until: ContinuousClock.Instant)] = [] // home bindings a link asked for (+LinkTabs)
    /// Tabs whose localhost is a chat's machine, by tab id, whatever machine's tree holds them:
    /// a Cloud chat's sign-in page (Claude's automatic page, AgentPaneSignInPage.swift), whose
    /// approve redirects to `http://localhost:<port>/callback` on the chat's machine. Kept in
    /// `UserDefaults` too (as ``ProxiedBrowserTabs`` keeps its tabs), so a restored tab is still
    /// bound after a relaunch: with its machine gone or remote localhost off, its loopback page
    /// stays blank, never this Mac's localhost. A live tab is never unbound: past
    /// ``boundLimit`` only the bindings of closed tabs are dropped.
    private(set) var boundTabs: [String: SignInBinding] = [:]
    private var boundOrder: [String] = []
    let defaults: UserDefaults
    public static let boundDefaultsKey = "cmux.next.browser.chatMachineTabs"
    static let boundLimit = 256

    /// `page`, made in the profile's store with a `.noLoopback` guard, is for a tab whose localhost
    /// is the machine of daemon `machine` (a chat's): the tab that adopts it within a minute
    /// (``adoptPage(_:key:)``) routes its loopback pages there, through that machine's
    /// `loopback-forward-v1`, so the person's own store keeps every other page.
    public func expectPage(_ page: AnyObject, machine: String) {
        expectPage(page, binding: SignInBinding(machine: machine))
    }

    /// An approval can reach only its active machine's callback.
    package func expectCallbackPage(_ page: AnyObject, machine: String?, port: UInt16, owner: String? = nil,
                                    current: @escaping @MainActor () -> Bool, closePending: (@MainActor () -> Void)? = nil) {
        expectPage(page, binding: SignInBinding(machine: machine, callback: .active(port: port, owner: owner, current: current)),
                   close: closePending)
    }

    package func isSignInApprovalTab(_ key: String) -> Bool { boundTabs[key]?.callback != nil }

    package func allowsSignInCallback(_ url: URL, in key: String) -> Bool {
        boundTabs[key]?.callback?.allows(url) == true
    }

    /// Invalidate the callback before closing its live tab, including one still being adopted.
    package func endSignInApproval(owner: String, machine: String? = nil) -> [String] {
        let matches = { (binding: SignInBinding) in
            (machine == nil || machine == binding.machine) && Self.isApproval(binding, ownedBy: owner)
        }
        let pending = expectedPages.filter { matches($0.value.binding) }
        for key in pending.keys { expectedPages[key] = nil }
        for page in pending.values { page.close?() }
        let keys = boundTabs.compactMap { matches($0.value) ? $0.key : nil }
        for key in keys {
            if let binding = boundTabs[key] { boundTabs[key] = SignInBinding(machine: binding.machine, callback: .restored) }
        }
        return keys
    }

    private static func isApproval(_ binding: SignInBinding, ownedBy owner: String) -> Bool {
        if case .active(_, let boundOwner, _) = binding.callback { return boundOwner == owner }
        return false
    }

    private func expectPage(_ page: AnyObject, binding: SignInBinding, close: (@MainActor () -> Void)? = nil) {
        let now = ContinuousClock.now
        expectedPages = expectedPages.filter { $0.value.until > now }
        expectedPages[ObjectIdentifier(page)] = (binding, now + .seconds(60), close)
    }

    /// A page installed for tab `key`: the tab takes the machine a page made for it was expected
    /// for (``expectPage(_:machine:)``). Nothing for any other page.
    public func adoptPage(_ page: AnyObject, key: String) {
        if !expectedTabs.isEmpty { adoptTab(key) }
        guard !expectedPages.isEmpty, let expected = expectedPages.removeValue(forKey: ObjectIdentifier(page)),
              expected.until > .now else { return }
        bind(key, binding: expected.binding)
    }

    /// A stand-in tab's page moves to its daemon tab (`TabContentCache.moveBrowser`): the machine the stand-in took
    /// for that page (``adoptPage(_:key:)``) moves with it, so the daemon's tab never loads this Mac's localhost.
    /// Nothing when the stand-in has no binding or the daemon's tab has its own.
    package func moveBinding(from old: String, to new: String) {
        guard old != new, boundTabs[new] == nil, let binding = boundTabs.removeValue(forKey: old) else { return }
        boundOrder.removeAll { $0 == old }
        bind(new, binding: binding)
    }

    /// Tab `key` takes daemon `machine`'s localhost, kept across relaunches.
    func bind(_ key: String, binding: SignInBinding) {
        if boundTabs.updateValue(binding, forKey: key) == nil { boundOrder.append(key) }
        if boundOrder.count > Self.boundLimit {
            // Only closed tabs' bindings go (a tab not on any machine now); a live tab keeps its own.
            let gone = Set(boundOrder.filter { tab(id: $0) == nil }.prefix(boundOrder.count - Self.boundLimit))
            boundOrder.removeAll { gone.contains($0) }
            for id in gone { boundTabs.removeValue(forKey: id) }
        }
        // Restored Settings approval tabs stay bound but their live callback expires with the app.
        defaults.set(boundOrder.compactMap { id in
            boundTabs[id].map { id + "\t" + ($0.machine ?? "") + ($0.callback == nil ? "" : "\tcallback") }
        }, forKey: Self.boundDefaultsKey)
    }

    /// The route of a tab bound to daemon `machine`: that machine's, as for a tab of its own tree
    /// (the person's per-workspace choice aside), This Mac's for a tab bound here; a machine no longer here is not reached.
    private func boundRoute(_ machine: String, engine: BrowserEngineKind) -> RemoteLocalhostRoute {
        if let proxied = proxyMachines[machine] {
            return engine == .cef ? .machine(proxied.name) : .thisMacInstead(proxied.name, .webKit)
        }
        guard let daemon = machines.daemon(machine: machine) else { return .thisMacInstead(machine, .updateMachine) }
        return route(daemon: daemon, workspace: nil, engine: engine)
    }

    // MARK: Open Desktop

    /// The host suffix of an Open Desktop page: `<machine id>.cloud-desktop.localhost`, a name
    /// under `.localhost` (loopback by the remote-localhost rule) that carries its machine, so the
    /// route follows the page's own URL through relaunches, moves and hibernation.
    static let desktopHostSuffix = BrowserNavigationGuard.cloudDesktopHostSuffix

    /// The Cloud machine an Open Desktop page of a tab names: only for a tab of this Mac's daemon.
    static func desktopMachine(url: URL?, tabIsLocal: Bool) -> String? {
        tabIsLocal ? desktopMachine(url: url) : nil
    }

    /// The Cloud machine an Open Desktop page names; nil for any other URL.
    public static func desktopMachine(url: URL?) -> String? {
        guard let host = url?.host(percentEncoded: false)?.lowercased(), host.hasSuffix(desktopHostSuffix) else { return nil }
        let label = String(host.dropLast(desktopHostSuffix.count))
        return isLabel(label) ? label : nil
    }

    private static func isLabel(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 63 && text.first != "-" && text.last != "-"
            && text.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }

    /// 16 hex digits of SHA-256 over the daemon `registry_id`.
    public static func machineKey(registryID: String) -> String {
        SHA256.hash(data: Data(registryID.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The same short name as the machine badge of the machine's terminal
    /// tabs (Cloud title or SSH host), else the daemon's session name.
    public func machineName(of daemon: DaemonService) -> String {
        machines.machineBadge(daemon.machineID) ?? daemon.identity?.session ?? daemon.machineID
    }

    // MARK: Badge

    /// The machine chip of a browser tab showing `url`: shown only for a
    /// loopback page of a tab whose machine is not this Mac. `known`: the tab's daemon and workspace id when the
    /// caller has them (a pane's strip item), so no store is searched for the tab: that search reads the whole
    /// session's tab list, and every create in the session then woke every browser tab's item.
    public func badge(for tab: TabModel, url: URL?, engine: BrowserEngineKind,
                      known: (daemon: DaemonService, workspace: String?)? = nil) -> (text: String, help: String)? {
        guard let url, LoopbackHost(url: url)?.isLoopback == true else { return nil }
        switch route(for: tab, engine: engine, url: url, known: known) {
        case .thisMac:
            return localChip(for: tab, daemon: known?.daemon)
        case .machine(let name):
            return (name, RemoteLocalhostStrings.helpMachine(name))
        case .thisMacInstead(let name, let reason):
            let help = switch reason {
            case .updateMachine: RemoteLocalhostStrings.helpUpdate(name)
            case .turnedOff: RemoteLocalhostStrings.helpTurnedOff
            case .webKit: RemoteLocalhostStrings.helpWebKit(name)
            }
            return (RemoteLocalhostStrings.thisMac, help)
        }
    }

    /// The tab with durable id `id` on any machine: one index lookup per machine (`DaemonStore.tab(id:)`). Every
    /// browser chrome asks this for its omnibar chip on each render; a walk of every workspace's tab lists made each
    /// chrome track every tab array and visit the session on each page-state tick.
    public func tab(id: String) -> TabModel? {
        for daemon in machines.daemons {
            if let tab = daemon.store.tab(id: id) { return tab }
        }
        return nil
    }

    // MARK: Transport

    func client(for daemon: DaemonService) -> LoopbackForwardClient {
        let key = ObjectIdentifier(daemon)
        if let client = clients[key] { return client }
        let client = LoopbackForwardClient(epoch: { [weak daemon] in await RemoteLocalhostService.connectionEpoch(of: daemon) }) { [weak daemon] in
            guard let daemon else { throw DaemonError.notConnected }
            return try await daemon.endpoint()
        }
        clients[key] = client
        return client
    }

    /// `daemon`'s connection epoch (0 once it is gone), read on the main actor by an awaited call, not a hop.
    private static func connectionEpoch(of daemon: DaemonService?) -> Int {
        daemon?.store.connectionEpoch ?? 0
    }

    /// The forwarding connection of `machine` (browser runtimes and their
    /// streams use it too, cx-2cob slice 2); nil for a machine with no daemon here.
    public func loopbackClient(machine: String) -> LoopbackForwardClient? {
        machines.daemon(machine: machine).map { client(for: $0) }
    }

    /// Opens a byte stream to `port` on the loopback of `machine` over its
    /// forwarding connection; nil for a machine with no daemon here.
    public func loopbackOpener(machine: String) -> (@Sendable (UInt16) async throws -> LoopbackStream)? {
        guard let client = loopbackClient(machine: machine) else { return nil }
        return { port in try await client.open(host: "127.0.0.1", port: port) }
    }

    /// Registers an authenticated `cmux-cloud` proxy behind the peer-checked app proxy.
    ///
    /// - Parameters:
    ///   - machineKey: The stable, non-secret key used for this machine's Chromium store.
    ///   - machineName: The machine name shown by the browser badge and error page.
    ///   - incarnation: The `cmux-cloud` process incarnation that owns this route.
    ///   - generation: The `cmux-cloud` link generation that owns this route.
    ///   - proxyPort: The loopback port returned by `cloud.browser.open`.
    ///   - proxyUsername: The HMAC user name returned by `cloud.browser.open`.
    ///   - proxyPassword: The random HMAC secret returned by `cloud.browser.open`.
    /// - Returns: A Chromium machine store that points only at the app's peer-checked proxy.
    public func cloudBrowserStore(
        machineKey: String,
        machineName: String,
        incarnation: UInt64,
        generation: UInt64,
        proxyPort: UInt16,
        proxyUsername: String,
        proxyPassword: String
    ) async throws -> BrowserMachineStore {
        let opener = CloudProxyLoopbackOpener(
            proxyPort: proxyPort,
            credential: ProxyCredential(username: proxyUsername, password: proxyPassword)
        )
        let port = try await proxy.listen(
            for: machineKey,
            incarnation: incarnation,
            generation: generation,
            route: .init(
                machineName: machineName,
                opener: opener,
                allowsDirectDestinations: false
            )
        )
        return BrowserMachineStore(machineKey: machineKey, machineName: machineName, proxyPort: port)
    }

    // MARK: Machines behind another process's proxy (Cloud v2)

    /// The id prefix of a machine reached through such a proxy: never a daemon's `machineID`.
    public static let proxyMachinePrefix = "cloud-v2:"

    /// Machine `id` (``proxyMachinePrefix`` and its Cloud v2 id) is reached through the authenticated proxy on
    /// 127.0.0.1:`port` that the Cloud v2 bridge runs for it (cloud-ts apps/cmux-bridge/src/browser.ts): a tab bound
    /// to it (``expectPage(_:machine:)``) sends its loopback pages there. A newer call replaces the route (the
    /// bridge restarted). False for an id without the prefix.
    ///
    /// `everyHost`: the tab is the Cloud's browser, all of it in the machine's store, and where each request leaves
    /// from is its egress switch's choice (``cloudBrowserEgress(machine:)``: localhost from the machine and the rest
    /// from this Mac by default). Without it only the tab's loopback pages go to the machine, as before.
    @discardableResult
    public func setProxyMachine(_ id: String, name: String, port: UInt16, username: String, password: String, everyHost: Bool = false) -> Bool {
        guard id.hasPrefix(Self.proxyMachinePrefix), id.count > Self.proxyMachinePrefix.count else { return false }
        let opener = CloudProxyLoopbackOpener(proxyPort: port, credential: ProxyCredential(username: username, password: password))
        proxyMachines[id] = (name: name, opener: opener, everyHost: everyHost)
        return true
    }

    /// Whether proxy machine `id` carries every host of its tabs (``setProxyMachine(_:name:port:username:password:everyHost:)``).
    public func proxyMachineCarriesEveryHost(_ id: String) -> Bool { proxyMachines[id]?.everyHost == true }

    /// Whether `id` is a machine reached through another process's proxy that is known now.
    public func isProxyMachine(_ id: String) -> Bool { proxyMachines[id] != nil }

    /// A new page's configuration for a tab bound to proxy machine `id`: local-egress URLs use the user's
    /// local cmux browser profile store with the appropriate navigation guard, while Cloud-egress URLs stay
    /// isolated in the machine's derived store behind `RemoteLocalhostProxy`. Nil when unknown or proxy failed.
    public func boundConfiguration(forProxyMachine id: String, url: URL?, base: BrowserTabConfiguration) async -> BrowserTabConfiguration? {
        guard let proxied = proxyMachines[id] else { return nil }
        var configuration = base
        configuration.initialURL = url
        if proxied.everyHost { return await cloudBrowserConfiguration(configuration, machine: id, url: url) }
        if let url, LoopbackHost(url: url)?.isLoopback == true {
            return await proxiedConfiguration(configuration, machine: id, url: url)
        }
        configuration.machineStore = nil
        configuration.navigationGuard = .noLoopback
        return configuration
    }

    func proxiedConfiguration(_ base: BrowserTabConfiguration, machine id: String, url: URL? = nil) async -> BrowserTabConfiguration? {
        guard let proxied = proxyMachines[id] else { return nil }
        let egress = proxied.everyHost ? cloudBrowserEgress(machine: id) : .automatic, key = cloudStoreKey(machine: id)
        let port: UInt16
        do {
            port = try await proxy.listen(for: key, route: proxyRoute(proxied, machine: id))
            if proxied.everyHost, cloudBrowserEgress(machine: id) != egress {
                let current = cloudBrowserEgress(machine: id)
                if current == .local { proxy.closeListener(for: key) } else { _ = try? await proxy.listen(for: key, route: proxyRoute(proxied, machine: id)); proxy.dropConnections(for: key) }
                return await cloudBrowserConfiguration(base, machine: id, url: url)
            }
        } catch {
            logger.error("remote-localhost proxy for \(proxied.name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        var configuration = base
        configuration.machineStore = BrowserMachineStore(machineKey: key, machineName: proxied.name, proxyPort: port)
        configuration.navigationGuard = (proxied.everyHost && egress == .cloud) ? .none : .loopbackOnly
        return configuration
    }

    private var debugClients: [String: LoopbackForwardClient] = [:]
    /// The last store plan per tab id (`debug.remote-localhost`), bounded by
    /// the number of Chromium pages created this session.
    private var plans: [String: String] = [:]

    private func debugClient(_ socket: String) -> LoopbackForwardClient {
        if let client = debugClients[socket] { return client }
        let client = LoopbackForwardClient { DaemonEndpoint(socketPath: socket) }
        debugClients[socket] = client
        return client
    }

    /// Proxy port, counters and recent outcomes (`debug.remote-localhost`).
    public func report() -> CmuxNextSettings.JSONValue {
        typealias JSONValue = CmuxNextSettings.JSONValue
        let stats = proxy.stats
        let counters: [String: Int] = [
            "accepted": stats.accepted, "unauthorized": stats.unauthorized, "tunnels": stats.tunnels,
            "direct": stats.direct, "refused_local": stats.refusedLocal, "failures": stats.failures, "open": stats.open,
        ]
        let ports: [String: JSONValue] = proxy.machinePorts.mapValues { .number(Double($0)) }
        let proxyCounters: [String: JSONValue] = counters.mapValues { .number(Double($0)) }
        let debugSocketValue: JSONValue = debugSocket.map(JSONValue.string) ?? .null
        // Tabs bound to a chat's machine (a Cloud chat's sign-in page): tab id to that machine's name.
        var bound: [String: JSONValue] = [:]
        for (tab, binding) in boundTabs {
            guard let machine = binding.machine else {
                bound[tab] = .null
                continue
            }
            let name: String = machines.daemon(machine: machine).map(machineName(of:)) ?? machine
            bound[tab] = .string(name)
        }
        let fields: [String: JSONValue] = [
            "ports": .object(ports),
            "enabled": .bool(setting.enabled),
            "machines": .number(Double(clients.count + debugClients.count)),
            "debug_socket": debugSocketValue,
            "proxy": .object(proxyCounters),
            "recent": .array(proxy.recentEvents.map(JSONValue.string)),
            "plans": .object(plans.mapValues(JSONValue.string)),
            "bound": .object(bound),
            "cloud_egress": .object(cloudEgressReport().mapValues(JSONValue.string)),
        ]
        return .object(fields)
    }

    /// Closes the forwarding connection of a machine that left the registry:
    /// its streams and browser runtimes end with it.
    public func closeClient(of daemon: DaemonService) {
        guard let client = clients.removeValue(forKey: ObjectIdentifier(daemon)) else { return }
        // task-owner: one connection close; ends when the client has closed.
        Task { await client.close() }
    }

    public func shutdown() async {
        proxy.stop()
        for client in clients.values { await client.close() }
        for client in debugClients.values { await client.close() }
        clients.removeAll()
        debugClients.removeAll()
    }
}
