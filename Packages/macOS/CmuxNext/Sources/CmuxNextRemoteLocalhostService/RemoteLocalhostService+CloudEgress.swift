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

    /// Sets Cloud browser machine `id`'s egress. When its proxy listener runs, the listener takes the new route at
    /// once and its open connections end. False for a machine that is not a Cloud browser's.
    @discardableResult
    public func setCloudBrowserEgress(_ egress: CloudBrowserEgress, machine id: String) async -> Bool {
        guard let proxied = proxyMachines[id], proxied.everyHost else { return false }
        var choices = loadedCloudEgress()
        choices[id] = egress == .automatic ? nil : egress
        cloudEgress = choices
        saveCloudEgress(choices)
        let key = Self.machineKey(registryID: id)
        guard proxy.machinePorts[key] != nil else { return true }
        do {
            _ = try await proxy.listen(for: key, route: proxyRoute(proxied, machine: id))
        } catch {
            return true // the next page of the machine binds the listener again with the new route
        }
        proxy.dropConnections(for: key)
        return true
    }

    /// Gives browser tab `key`'s chrome state the omnibar's egress switch, read on every render (a tab bound to its
    /// Cloud machine after this shows it from then on). `browser` finds a live tab's entry, to reload the machine's
    /// tabs after a change.
    public func attachEgressSwitch(to state: BrowserChromeTabState, key: String, browser: @escaping @MainActor (String) -> BrowserEntry?) {
        state.egressSwitch = { [weak self] url in self?.egressSwitch(ofTab: key, url: url) }
        state.onEgressChoice = { [weak self] choice in self?.chooseEgress(choice, fromTab: key, browser: browser) }
    }

    /// What tab `key`'s egress switch shows for the page at `url`; nil for a tab that is not a Cloud browser's.
    public func egressSwitch(ofTab key: String, url: URL?) -> BrowserEgressSwitch? {
        guard let cloud = cloudBrowser(ofTab: key) else { return nil }
        let choice = BrowserEgressSwitch.Choice(rawValue: cloud.egress.rawValue) ?? .automatic
        return BrowserEgressSwitch(choice: choice, leavesFromCloud: cloud.egress.leavesFromCloud(url: url), machineName: cloud.name)
    }

    /// Sets the egress of tab `key`'s Cloud machine, then reloads every tab of that machine on its new route (their
    /// open connections ended with the old one) and redraws their switches.
    func chooseEgress(_ choice: BrowserEgressSwitch.Choice, fromTab key: String, browser: @escaping @MainActor (String) -> BrowserEntry?) {
        guard let cloud = cloudBrowser(ofTab: key), let egress = CloudBrowserEgress(rawValue: choice.rawValue), egress != cloud.egress else { return }
        // task-owner: one egress change; ends once the proxy took the route and the machine's tabs reloaded.
        Task { [weak self] in
            guard let self, await setCloudBrowserEgress(egress, machine: cloud.machine) else { return }
            for tab in tabs(boundTo: cloud.machine) {
                guard let entry = browser(tab) else { continue }
                entry.state.refreshEgressSwitch()
                if entry.tab.state.url != nil { entry.tab.reload() }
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
