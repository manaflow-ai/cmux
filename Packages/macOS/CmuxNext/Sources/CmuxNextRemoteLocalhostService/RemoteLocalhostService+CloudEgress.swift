public import CmuxNextBrowser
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
    /// UserDefaults key of the choices that are not ``CloudBrowserEgress/automatic``: machine id to raw value.
    public static let cloudEgressDefaultsKey = "cmux.next.browser.cloudEgress"

    /// The egress choice of Cloud browser machine `id`: ``CloudBrowserEgress/automatic`` unless switched.
    public func cloudBrowserEgress(machine id: String) -> CloudBrowserEgress {
        loadedCloudEgress()[id] ?? .automatic
    }

    /// The Cloud browser machine of browser tab `key` and its egress choice; nil for any other tab (a tab of this
    /// Mac, an SSH or remote Mac machine's tab, a proxy machine that carries only its own localhost), which shows
    /// no switch.
    public func cloudBrowser(ofTab key: String) -> (machine: String, name: String, egress: CloudBrowserEgress)? {
        guard let machine = boundMachine(ofTab: key), let proxied = proxyMachines[machine], proxied.everyHost else { return nil }
        return (machine, proxied.name, cloudBrowserEgress(machine: machine))
    }

    /// Browser tabs bound to machine `id` (each gets the switch's change: a reload and a new icon).
    public func tabs(boundTo id: String) -> [String] {
        boundTabs.compactMap { $0.value.machine == id ? $0.key : nil }.sorted()
    }

    /// The Chromium store and proxy listener key of machine `id` under `egress`: the machine's own key, or a second
    /// one while localhost is this Mac's (``CloudBrowserEgress/localhostIsThisMac``), so the two localhosts never
    /// share cookies, caches or service workers.
    func cloudStoreKey(machine id: String, egress: CloudBrowserEgress) -> String {
        Self.machineKey(registryID: egress.localhostIsThisMac ? id + "#this-mac" : id)
    }

    /// What a change of a machine's egress asks of its open tabs.
    public enum EgressChange: Sendable, Equatable {
        /// Nothing changed (not a Cloud browser's machine, or the same choice).
        case none
        /// Same store, new route: reload the tabs.
        case reload
        /// Another store (localhost changed sides): re-create the tabs' pages in it.
        case recreate
    }

    /// Sets Cloud browser machine `id`'s egress. A listener of the store it uses takes the new route at once, and
    /// the connections opened on the old route end.
    @discardableResult
    public func setCloudBrowserEgress(_ egress: CloudBrowserEgress, machine id: String) async -> EgressChange {
        guard let proxied = proxyMachines[id], proxied.everyHost else { return .none }
        let old = cloudBrowserEgress(machine: id)
        guard old != egress else { return .none }
        var choices = loadedCloudEgress()
        choices[id] = egress == .automatic ? nil : egress
        cloudEgress = choices
        saveCloudEgress(choices)
        let oldKey = cloudStoreKey(machine: id, egress: old), newKey = cloudStoreKey(machine: id, egress: egress)
        if proxy.machinePorts[newKey] != nil {
            // A failed listen leaves the next page of the machine to bind it again with the new route.
            _ = try? await proxy.listen(for: newKey, route: proxyRoute(proxied, machine: id))
        }
        if oldKey == newKey {
            proxy.dropConnections(for: oldKey)
            return .reload
        }
        // Store key changed (to or from `.local`): close the old store's listener completely so
        // lingering Service Workers or unrecreated tabs cannot keep using the old route.
        proxy.closeListener(for: oldKey)
        return .recreate
    }

    /// Gives browser tab `key`'s chrome state the omnibar's egress switch, read on every render (a tab bound to its
    /// Cloud machine after this shows it from then on). `browser` finds a live tab's entry, to reload the machine's
    /// tabs after a change.
    /// `recreate` re-makes a tab's page at a URL with its store looked up again (`TabContentCache.reroute`).
    public func attachEgressSwitch(to state: BrowserChromeTabState, key: String, browser: @escaping @MainActor (String) -> BrowserEntry?,
                                   recreate: @escaping @MainActor (String, URL?) -> Void) {
        state.egressSwitch = { [weak self] url in self?.egressSwitch(ofTab: key, url: url) }
        state.onEgressChoice = { [weak self] choice in _ = self?.chooseEgress(choice, fromTab: key, browser: browser, recreate: recreate) }
    }

    /// What tab `key`'s egress switch shows for the page at `url`; nil for a tab that is not a Cloud browser's.
    public func egressSwitch(ofTab key: String, url: URL?) -> BrowserEgressSwitch? {
        guard let cloud = cloudBrowser(ofTab: key) else { return nil }
        let choice = BrowserEgressSwitch.Choice(rawValue: cloud.egress.rawValue) ?? .automatic
        return BrowserEgressSwitch(choice: choice, leavesFromCloud: cloud.egress.leavesFromCloud(url: url), machineName: cloud.name)
    }

    /// Sets the egress of tab `key`'s Cloud machine, then reloads every tab of that machine on its new route (their
    /// open connections ended with the old one), or re-makes their pages in the other store when localhost changed
    /// sides, and redraws their switches.
    @discardableResult
    func chooseEgress(_ choice: BrowserEgressSwitch.Choice, fromTab key: String, browser: @escaping @MainActor (String) -> BrowserEntry?,
                      recreate: @escaping @MainActor (String, URL?) -> Void) -> Task<Void, Never>? {
        guard let cloud = cloudBrowser(ofTab: key), let egress = CloudBrowserEgress(rawValue: choice.rawValue), egress != cloud.egress else { return nil }
        // task-owner: one egress change; ends once the proxy took the route and the machine's tabs reloaded.
        return Task { [weak self] in
            guard let self else { return }
            let change = await setCloudBrowserEgress(egress, machine: cloud.machine)
            guard change != .none else { return }
            for tab in tabs(boundTo: cloud.machine) {
                guard let entry = browser(tab) else { continue }
                entry.state.refreshEgressSwitch()
                let url = entry.state.displayedURL(for: entry.tab.state)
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

    /// `debug.remote-localhost`'s `cloud_egress`: each Cloud browser machine known now and its choice.
    func cloudEgressReport() -> [String: String] {
        Dictionary(uniqueKeysWithValues: proxyMachines.filter(\.value.everyHost).keys.map { ($0, cloudBrowserEgress(machine: $0).rawValue) })
    }

    private func loadedCloudEgress() -> [String: CloudBrowserEgress] {
        if let cloudEgress { return cloudEgress }
        var choices: [String: CloudBrowserEgress] = [:]
        for (machine, raw) in defaults.dictionary(forKey: Self.cloudEgressDefaultsKey) ?? [:] {
            if let raw = raw as? String, let egress = CloudBrowserEgress(rawValue: raw), egress != .automatic { choices[machine] = egress }
        }
        cloudEgress = choices
        return choices
    }

    private func saveCloudEgress(_ choices: [String: CloudBrowserEgress]) {
        defaults.set(choices.mapValues(\.rawValue), forKey: Self.cloudEgressDefaultsKey) // one row per switched machine
    }
}
