import AppKit
import CmuxNextActions
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextTabs
import Foundation

extension AppServices {
    /// A pane or tab belongs to its own machine's daemon (cx-2cob): the
    /// browser tab service resolves both through the registry. The registry
    /// does not hold the cache, so the closures make no cycle.
    /// The omnibar chip of browser tab `key` at `url`: the machine whose
    /// localhost it sees (remote-localhost.md 6), else "This Mac" for a tab
    /// of another machine's workspace that runs here (cx-whr7: the page
    /// notice sits under a Chromium page's child window; the chip does not).
    func browserMachineBadge(key: String, url: URL?) -> (text: String, help: String)? {
        CloudChatFocus.browserOmnibarBadge(key: key, url: url, services: self)
    }

    /// The daemon of browser tab `key`: its record's, else the pane that
    /// holds it as a session-local tab.
    func daemon(ofBrowserTab key: String) -> DaemonService? {
        if let tab = cache.tabModel(key) { return machines.daemon(forTab: tab) }
        for window in windows.controllers {
            for pane in window.content?.panes.values.map({ $0 }) ?? []
            where window.state.localBrowserTabs[pane.paneKey].contains(where: { $0.id == key }) {
                return pane.daemon
            }
        }
        return nil
    }

    /// The omnibar computer chip's menu (``MachineLinks/badgeMenu(forTab:url:then:)``), then Open on <machine> (`browser.openOnMachine`).
    func machineBadgeMenu(key: String) -> NSMenu? {
        let daemon = daemon(ofBrowserTab: key).flatMap { $0.isLocal ? nil : $0 }, item = daemon.flatMap { _ in registry.makeMenuItem(for: "browser.openOnMachine") }
        item?.title = daemon.map { MachineBrowserStrings.openOn(machines.machineName($0.machineID) ?? $0.machineID) } ?? ""
        return machineLinks.badgeMenu(forTab: key, url: cache.existingBrowser(key)?.tab.state.url, then: item)
    }

    /// `browser.openOnMachine`: the tab's page moves to its machine (the
    /// machine browser page: running there, or why not yet).
    func openTabOnMachine(key: String) -> Bool {
        guard let daemon = daemon(ofBrowserTab: key), !daemon.isLocal else { return false }
        MachineBrowserPages(cache: cache).openOnMachine(key, machine: daemon.machineID)
        return true
    }

    func attachMachineBadgeMenu(_ entry: BrowserEntry) {
        guard let key = entry.state.tabKey else { return }
        entry.state.machineBadgeMenu = { [weak self] in self?.machineBadgeMenu(key: key) }; remoteLocalhost.attachEgressSwitch(to: entry.state, key: key, browser: { [weak self] in self?.cache.existingBrowser($0) }, recreate: { [weak self] in self?.cache.reroute($0, to: $1) }) // and the Cloud browser's egress switch
    }

    func wireBrowserTabMachines() {
        let machines = machines
        let browserTabs = cache.browserTabs
        browserTabs.daemonForPane = { pane in machines.daemon(forPane: pane) }
        browserTabs.daemonForTab = { tab in machines.daemon(forTab: tab) }
        browserTabs.daemons = { machines.daemons }
        browserTabs.machineName = { daemon in machines.machineName(daemon.machineID) ?? daemon.machineID }
        // Built now so it reads each machine's browser status when the machine connects.
        let hosts = machineBrowserHosts
        browserTabs.browserHostAvailable = { [weak hosts] machine in hosts?.available(machine) ?? false }
        // A forgotten machine's forwarding connection closes, so its browser runtimes stop.
        let localhost = remoteLocalhost
        browserTabs.localhostRoute = { [weak localhost] daemon, pane, engine in
            localhost?.route(daemon: daemon, workspace: daemon.store.workspace(containing: pane.handle)?.id, engine: engine)
        }
        // A forgotten Cloud machine's Dedicated agent machine state goes too (read again if it comes back).
        machines.onDaemonRemoved = { [weak localhost, weak self] daemon in
            localhost?.closeClient(of: daemon)
            self?.cloudVmHost.forget(daemon.machineID)
        }
        browserTabs.isIncognitoPane = { [weak self] pane in
            guard let self, let workspace = machines.daemon(forPane: pane).store.workspace(containing: pane.handle)?.id else { return false }
            return windows.isIncognito(workspace: workspace)
        }
    }
}
