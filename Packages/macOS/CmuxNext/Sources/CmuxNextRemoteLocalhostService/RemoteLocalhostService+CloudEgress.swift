public import CmuxNextBrowserCore
import CmuxNextDaemon
public import CmuxNextRemoteLocalhost
public import Foundation

/// The Cloud browser's egress switch (https://github.com/manaflow-ai/cmux/issues/76303, remote-localhost.md 2.1):
/// whether a Cloud browser tab's requests leave from this Mac or from its Cloud machine. By default localhost is
/// the machine's and every other host connects from this Mac; the omnibar's switch sends every host one way.
///
/// The choice belongs to the machine (``CloudBrowserEgress``: its tabs share one store and one proxy listener) and
/// is kept across relaunches. A change replaces the listener's route and ends its open connections, so no
/// keep-alive or tunnel Chromium opened before keeps the old way; the App reloads the machine's tabs.
extension RemoteLocalhostService {
    /// UserDefaults key of the choices that are not the machine's ``defaultEgress(machine:)``: machine id to raw value.
    public static let cloudEgressDefaultsKey = "cmux.next.browser.cloudEgress"

    /// The egress choice of Cloud or SSH browser machine `id`: its ``defaultEgress(machine:)`` unless switched.
    public func cloudBrowserEgress(machine id: String) -> CloudBrowserEgress {
        loadedCloudEgress()[id] ?? defaultEgress(machine: id)
    }

    /// A Cloud browser starts ``CloudBrowserEgress/automatic`` (localhost from the machine); an SSH host's workspace
    /// browses every site through the host, as cmux Classic's `cmux ssh` did, until the switch says otherwise (cmux#76980).
    public func defaultEgress(machine id: String) -> CloudBrowserEgress {
        proxyMachines[id] == nil && machines.isSSHMachine(id) ? .cloud : .automatic
    }

    /// The Cloud or SSH browser machine of browser tab `key` and its egress choice; nil for any other tab (a tab
    /// of this Mac, an older remote machine without `remote-egress-v1`, or a proxy machine that carries only its
    /// own localhost), which shows no switch.
    public func cloudBrowser(ofTab key: String) -> (machine: String, name: String, egress: CloudBrowserEgress)? {
        if let machine = boundMachine(ofTab: key), let proxied = proxyMachines[machine], proxied.everyHost {
            return (machine, proxied.name, cloudBrowserEgress(machine: machine))
        }
        guard boundTabs[key] == nil, let tab = tab(id: key) else { return nil }
        let daemon = machines.remoteDaemon(forTab: tab)
        guard !daemon.isLocal,
              daemon.supports(DaemonCapability.loopbackForward.rawValue),
              daemon.supports(DaemonCapability.remoteEgress.rawValue) else { return nil }
        let workspace = daemon.store.pane(containing: tab.surface).flatMap { daemon.store.workspace(containing: $0.handle) }
        guard isEnabled(workspace: workspace?.id) else { return nil }
        return (daemon.machineID, machineName(of: daemon), cloudBrowserEgress(machine: daemon.machineID))
    }

    /// Browser tabs bound to machine `id` (each gets the switch's change: a reload and a new icon).
    public func tabs(boundTo id: String) -> [String] {
        boundTabs.compactMap { $0.value.machine == id ? $0.key : nil }.sorted()
    }

    /// Browser tabs affected by an egress change on machine `id`: bound tabs plus browser tabs in a remote daemon's workspaces.
    func egressTabs(forMachine id: String) -> [String] {
        var result = Set(tabs(boundTo: id))
        if let daemon = machines.remoteDaemon(machine: id), !daemon.isLocal {
            for workspace in daemon.store.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes {
                        for tab in pane.tabs where tab.kind == .browser && boundTabs[tab.id] == nil {
                            result.insert(tab.id)
                        }
                    }
                }
            }
        }
        return result.sorted()
    }

    /// The Chromium store and proxy listener key of machine `id` under `egress`: the machine's own key, or a second
    /// one while localhost is this Mac's (``CloudBrowserEgress/localhostIsThisMac``), so the two localhosts never
    /// share cookies, caches or service workers.
    func cloudStoreKey(machine id: String, egress: CloudBrowserEgress) -> String {
        Self.machineKey(registryID: egress.localhostIsThisMac ? id + "#this-mac" : id)
    }

    /// The derived Chromium store and proxy listener key of Cloud machine `id`, used strictly for pages egressing
    /// from the Cloud machine (`.automatic` loopback and `.cloud` all hosts). Local-egress pages (`.automatic`
    /// non-loopback and `.local`) run in the user's local browser profile store (`machineStore == nil`) so local
    /// cookies apply directly from this Mac without ever being copied or exposed to the Cloud VM.
    func cloudStoreKey(machine id: String) -> String {
        Self.machineKey(registryID: id)
    }

    /// Configures a Cloud browser tab at `url` for machine `id` under its current egress choice:
    /// local-egress URLs use the user's local browser profile store with a navigation guard; Cloud-egress
    /// URLs stay isolated in the machine's derived store behind `RemoteLocalhostProxy`.
    func cloudBrowserConfiguration(_ base: BrowserTabConfiguration, machine id: String, url: URL?) async -> BrowserTabConfiguration? {
        var configuration = base
        switch RemoteLocalhostStorePlan.plan(cloudEgress: cloudBrowserEgress(machine: id), url: url) {
        case .profile(let guardMode):
            configuration.machineStore = nil
            configuration.navigationGuard = guardMode
            return configuration
        case .derived:
            return await proxiedConfiguration(configuration, machine: id, url: url)
        case .blank:
            return nil
        }
    }

    /// What a change of a machine's egress asks of its open tabs.
    public enum EgressChange: Sendable, Equatable {
        /// Nothing changed (not a Cloud browser's machine, or the same choice).
        case none
        /// Same store, new route: reload the tabs.
        case reload
        /// Another store or navigation guard: re-create the tabs' pages cleanly.
        case recreate
    }

    /// Sets Cloud browser machine `id`'s egress. Switching to `.local` closes the Cloud derived listener
    /// completely; switching between `.automatic` and `.cloud` updates the derived listener's route and drops
    /// open connections. Returns `.recreate` so every open tab moves into its new store and navigation guard.
    @discardableResult
    public func setCloudBrowserEgress(_ egress: CloudBrowserEgress, machine id: String) async -> EgressChange {
        if let proxied = proxyMachines[id], proxied.everyHost {
            let old = cloudBrowserEgress(machine: id)
            guard old != egress else { return .none }
            var choices = loadedCloudEgress()
            choices[id] = egress == defaultEgress(machine: id) ? nil : egress
            cloudEgress = choices
            saveCloudEgress(choices)
            let key = cloudStoreKey(machine: id)
            if egress == .local {
                // Every site now runs in the user's local browser profile store: close the Cloud derived
                // listener completely so lingering Service Workers or unrecreated tabs cannot reuse it.
                proxy.closeListener(for: key)
            } else if proxy.machinePorts[key] != nil {
                // A failed listen leaves the next Cloud-egress page to bind it again with the new route.
                _ = try? await proxy.listen(for: key, route: proxyRoute(proxied, machine: id))
                proxy.dropConnections(for: key)
            }
            return .recreate
        }
        guard let daemon = machines.remoteDaemon(machine: id), !daemon.isLocal,
              daemon.supports(DaemonCapability.loopbackForward.rawValue),
              daemon.supports(DaemonCapability.remoteEgress.rawValue) else { return .none }
        let old = cloudBrowserEgress(machine: id)
        guard old != egress else { return .none }
        var choices = loadedCloudEgress()
        choices[id] = egress == defaultEgress(machine: id) ? nil : egress
        cloudEgress = choices
        saveCloudEgress(choices)
        let registryID = daemon.store.registryID ?? id
        let oldKey = cloudStoreKey(machine: registryID, egress: old)
        let newKey = cloudStoreKey(machine: registryID, egress: egress)
        let name = machineName(of: daemon)
        let opener = DaemonLoopbackOpener(client: client(for: daemon))
        if proxy.machinePorts[newKey] != nil {
            _ = try? await proxy.listen(for: newKey, route: egress.route(machineName: name, opener: opener))
        }
        if oldKey != newKey {
            proxy.closeListener(for: oldKey)
        } else {
            proxy.dropConnections(for: oldKey)
        }
        // In `.automatic`, non-loopback SSH workspace tabs live in the profile store rather than the derived store,
        // so moving to or from `.automatic` recreates tabs to place them in the right store.
        return (oldKey != newKey || old == .automatic || egress == .automatic) ? .recreate : .reload
    }

    /// Gives browser tab `key`'s chrome state the omnibar's egress switch, read on every render (a tab bound to its
    /// Cloud machine after this shows it from then on). `browser` finds a live tab's entry, to reload the machine's
    /// tabs after a change.
    /// `recreate` re-makes a tab's page at a URL with its store looked up again (`TabContentCache.reroute`).
    public func attachEgressSwitch(to state: any BrowserEgressChromeState, key: String, browser: @escaping @MainActor (String) -> (any BrowserLiveTabEntry)?,
                                   recreate: @escaping @MainActor (String, URL?) -> Void) {
        state.egressSwitch = { [weak self] url in self?.egressSwitch(ofTab: key, url: url) }
        state.onEgressChoice = { [weak self] choice in _ = self?.chooseEgress(choice, fromTab: key, browser: browser, recreate: recreate) }
    }

    /// What tab `key`'s egress switch shows for the page at `url`; nil for a tab that is not a Cloud browser's.
    public func egressSwitch(ofTab key: String, url: URL?) -> BrowserEgressSwitch? {
        guard let cloud = cloudBrowser(ofTab: key) else { return nil }
        let choice = BrowserEgressSwitch.Choice(rawValue: cloud.egress.rawValue) ?? .automatic
        return BrowserEgressSwitch(choice: choice, leavesFromCloud: cloud.egress.leavesFromCloud(url: url), machineName: cloud.name,
                                   machineIsCloud: proxyMachines[cloud.machine] != nil || !machines.isSSHMachine(cloud.machine))
    }

    /// Sets the egress of tab `key`'s Cloud machine, then reloads every tab of that machine on its new route (their
    /// open connections ended with the old one), or re-makes their pages in the other store when localhost changed
    /// sides, and redraws their switches.
    @discardableResult
    func chooseEgress(_ choice: BrowserEgressSwitch.Choice, fromTab key: String, browser: @escaping @MainActor (String) -> (any BrowserLiveTabEntry)?,
                      recreate: @escaping @MainActor (String, URL?) -> Void) -> Task<Void, Never>? {
        guard let cloud = cloudBrowser(ofTab: key), let egress = CloudBrowserEgress(rawValue: choice.rawValue), egress != cloud.egress else { return nil }
        // task-owner: one egress change; ends once the proxy took the route and the machine's tabs reloaded.
        return Task { [weak self] in
            guard let self else { return }
            let change = await setCloudBrowserEgress(egress, machine: cloud.machine)
            guard change != .none else { return }
            for tab in egressTabs(forMachine: cloud.machine) {
                guard let entry = browser(tab) else { continue }
                entry.egressChromeState.refreshEgressSwitch()
                let url = entry.effectiveURL
                if change == .recreate {
                    recreate(tab, url)
                } else if url != nil {
                    entry.tab.reload()
                }
            }
        }
    }

    /// The proxy route of proxy machine `proxied`: a Cloud browser's (`everyHost`) follows its egress choice; any
    /// other proxy machine's tabs send only their loopback pages there.
    func proxyRoute(_ proxied: (name: String, opener: CloudProxyLoopbackOpener, everyHost: Bool), machine id: String) -> RemoteLocalhostProxy.Route {
        guard proxied.everyHost else { return .init(machineName: proxied.name, opener: proxied.opener) }
        return cloudBrowserEgress(machine: id).route(machineName: proxied.name, opener: proxied.opener)
    }

    /// Remote daemon (SSH) egress configuration when the machine's egress switch is set to `.cloud` or `.local`.
    func daemonEgressConfigurationIfNeeded(for tab: TabModel, route: RemoteLocalhostRoute,
                                           base: BrowserTabConfiguration) async -> BrowserTabConfiguration? {
        guard boundTabs[tab.id] == nil, case .machine(let name) = route else { return nil }
        let daemon = machines.remoteDaemon(forTab: tab)
        guard !daemon.isLocal, daemon.supports(DaemonCapability.remoteEgress.rawValue) else { return nil }
        let egress = cloudBrowserEgress(machine: daemon.machineID)
        guard egress != .automatic else { return nil }
        return await daemonEgressConfiguration(base, daemon: daemon, name: name, egress: egress)
    }

    func daemonEgressConfiguration(_ base: BrowserTabConfiguration, daemon: any RemoteLocalhostDaemon, name: String,
                                   egress: CloudBrowserEgress) async -> BrowserTabConfiguration? {
        guard let registryID = daemon.store.registryID else { return nil }
        let key = cloudStoreKey(machine: registryID, egress: egress)
        let opener = DaemonLoopbackOpener(client: client(for: daemon))
        let port: UInt16
        do {
            port = try await proxy.listen(for: key, route: egress.route(machineName: name, opener: opener))
            if cloudBrowserEgress(machine: daemon.machineID) != egress {
                let latest = cloudBrowserEgress(machine: daemon.machineID)
                if cloudStoreKey(machine: registryID, egress: latest) != key {
                    proxy.closeListener(for: key)
                }
                if latest == .automatic { return await derivedConfiguration(base, daemon: daemon, name: name) }
                return await daemonEgressConfiguration(base, daemon: daemon, name: name, egress: latest)
            }
        } catch {
            return nil
        }
        var configuration = base
        configuration.machineStore = BrowserMachineStore(machineKey: key, machineName: name, proxyPort: port)
        configuration.navigationGuard = .none
        return configuration
    }

    /// `debug.remote-localhost`'s `cloud_egress`: each Cloud or SSH browser machine known now and its choice.
    func cloudEgressReport() -> [String: String] {
        var report = Dictionary(uniqueKeysWithValues: proxyMachines.filter(\.value.everyHost).keys.map { ($0, cloudBrowserEgress(machine: $0).rawValue) })
        for daemon in machines.allLocalhostDaemons where !daemon.isLocal
            && daemon.supports(DaemonCapability.loopbackForward.rawValue)
            && daemon.supports(DaemonCapability.remoteEgress.rawValue) {
            report[daemon.machineID] = cloudBrowserEgress(machine: daemon.machineID).rawValue
        }
        return report
    }

    private func loadedCloudEgress() -> [String: CloudBrowserEgress] {
        if let cloudEgress { return cloudEgress }
        var choices: [String: CloudBrowserEgress] = [:]
        for (machine, raw) in defaults.dictionary(forKey: Self.cloudEgressDefaultsKey) ?? [:] {
            if let raw = raw as? String, let egress = CloudBrowserEgress(rawValue: raw) { choices[machine] = egress } // an SSH host's Automatic too
        }
        cloudEgress = choices
        return choices
    }

    private func saveCloudEgress(_ choices: [String: CloudBrowserEgress]) {
        defaults.set(choices.mapValues(\.rawValue), forKey: Self.cloudEgressDefaultsKey) // one row per switched machine
    }
}
