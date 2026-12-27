import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextRemoteLocalhostService
import CmuxNextServer
import Foundation
#if DEBUG
import CmuxNextRemoteBrowser
#endif

/// Tabs whose page runs on another machine (`MachineBrowserRecord`, cx-2cob slice 1), served for `cache`. Until a machine
/// has a browser host the tab shows `MachineBrowserPageTab`: why, the typed address and Open Locally Instead (slice 1a).
@MainActor
struct MachineBrowserPages {
    let cache: TabContentCache

    /// The record URL of a tab of another machine's tree that names that machine (never another one); nil otherwise.
    func recordURL(_ tab: TabModel) -> URL? {
        guard let services = cache.pageRequests.services else { return nil }
        let daemon = services.machines.daemon(forTab: tab)
        guard !daemon.isLocal else { return nil }
        return MachineBrowserRecord.owned(tab.url, byMachine: daemon.machineID)?.url
    }

    /// Another Mac's page waits for the person's click: says so on `entry`, with Load Page.
    func waits(_ entry: BrowserEntry, key: String) -> Bool {
        let tabs = cache.browserTabs
        if let page = entry.tab as? MachineBrowserPageTab {
            guard page.onStart != nil, !page.asked, !page.isStarting, waitsForPerson(page.record.machine, key: key) else { return false }
            let name = cache.pageRequests.services?.machines.machineName(page.record.machine) ?? page.record.machine
            entry.state.showNotice(JoinedMachine.pageWaits(name), action: (JoinedMachine.loadPage, { [weak page] in page?.reload() }), untilResolved: true)
            return true
        }
        guard let tab = tabs.tabModel(key), let url = tabs.waitingURL(tab) else { return false }
        entry.state.showNotice(JoinedMachine.pageWaits(tabs.machineName(tabs.daemon(for: tab))), action: (JoinedMachine.loadPage, { [weak page = entry.tab] in
            tabs.askedFor(tab)
            page?.load(url)
        }), untilResolved: true)
        return true
    }

    /// Whether tab `key` starts no browser on `machine` by itself: another of the person's Macs, and they did not ask for this tab.
    private func waitsForPerson(_ machine: String, key: String) -> Bool {
        cache.pageRequests.services?.machines.daemon(machine: machine)?.takesAutomaticChanges == false
            && cache.tabModel(key).map(cache.browserTabs.wasOpenedHere) != true
    }

    /// The not-ready page for `record` in tab `key`; `asked`: the person wants its browser now.
    func makePage(_ record: MachineBrowserRecord, key: String, engine: BrowserEngineKind, profile: BrowserProfileID, asked: Bool = false) -> MachineBrowserPageTab? {
        guard let services = cache.pageRequests.services else { return nil }
        let machines = services.machines, hosts = services.machineBrowserHosts
        let page = MachineBrowserPageTab(
            id: BrowserTabID(rawValue: key), engine: engine, profile: profile, record: record,
            state: { [weak machines, weak hosts] in
                let name = machines?.machineName(record.machine) ?? record.machine
                let daemon = machines?.daemon(machine: record.machine)
                return .resolve(name: name, isCloud: false,
                                connected: daemon?.connection != nil, installed: hosts?.installed(record.machine))
            },
            openLocally: { [weak cache] url in
                guard let cache else { return }
                MachineBrowserPages(cache: cache).openLocally(key, machine: record.machine, url: url)
            })
        page.startsWhenAsked = machines.daemon(machine: record.machine)?.takesAutomaticChanges == false
        page.asked = asked
        #if DEBUG
        page.onStart = { [weak cache, weak page] in
            guard let cache, let page else { return }
            if page.asked, let tab = cache.tabModel(key) { cache.browserTabs.askedFor(tab) }
            let pages = MachineBrowserPages(cache: cache)
            guard page.asked || !pages.waitsForPerson(record.machine, key: key) else {
                switch page.phase {
                case .failed, .tooOld: return // the reason stays, beside Load Page
                default: break
                }
                // No reason shows: the notice says that it waits (``waits(_:key:)``).
                let services = cache.pageRequests.services
                let shows = services?.machines.daemon(machine: record.machine)?.connection == nil || services?.machineBrowserHosts.installed(record.machine) == false
                return page.phase = shows ? nil : .ready
            }
            pages.start(page, key: key, profile: profile)
        }
        if services.machines.daemon(machine: record.machine)?.connection != nil, hosts.installed(record.machine) != false {
            page.onStart?()
        }
        #endif
        return page
    }

    #if DEBUG
    /// Starts the machine's browser for `page`; once it listens, the tab's page becomes the streamed page
    /// (`RemoteBrowserPages.machineTab`). A failure stays on the not-ready page with its reason; it checks again by itself.
    func start(_ page: MachineBrowserPageTab, key: String, profile: BrowserProfileID) {
        guard let services = cache.pageRequests.services else { return }
        let machine = page.record.machine, name = services.machines.machineName(machine) ?? machine, hosts = services.machineBrowserHosts
        guard services.machines.daemon(machine: machine)?.connection != nil else {
            page.phase = nil
            return
        }
        page.asked = false // one click is one start; a failure forgets the click below
        page.phase = .starting(name)
        // task-owner: one browser start; ends with its answer (the daemon's deadline bounds it).
        Task { [weak cache, weak page] in
            let result = await hosts.start(machine, url: page?.queuedURL)
            guard let cache, let page, cache.browsers[key]?.tab === page else {
                // The tab closed or changed meanwhile: nothing shows this browser.
                if case let .success(runtime) = result { hosts.stop(machine, runtime: runtime.runtime) }
                return
            }
            switch result {
            case let .success(runtime):
                guard let tab = RemoteBrowserPages.machineTab(key: key, profile: profile, machine: machine, runtime: runtime,
                                                               initialURL: page.queuedURL, services: services) else {
                    hosts.stop(machine, runtime: runtime.runtime)
                    page.phase = .failed(name, RemoteBrowserStrings.hostDidNotStart)
                    break
                }
                cache.swapPage(key, with: tab)
            case .failure(.notInstalled):
                page.phase = nil
            case .failure(.unsupported):
                page.phase = .tooOld(name)
            case .failure(.unavailable) where services.machines.daemon(machine: machine)?.connection == nil:
                page.phase = nil
            case let .failure(error):
                // The daemon's text starts with its own "did not start"; the page says that already.
                let reason = error.description
                let lead = "the browser did not start"
                let detail = reason.hasPrefix(lead) ? reason.dropFirst(lead.count).drop { ": ".contains($0) } : Substring(reason)
                page.phase = .failed(name, detail.isEmpty ? reason : String(detail))
            }
            page.asked = false // a Reload during the start was for that start
            guard page.startsWhenAsked, let entry = cache.browsers[key], entry.tab === page else { return }
            if let tab = cache.tabModel(key) { cache.browserTabs.openedTabs.forget(tab.surface, on: cache.browserTabs.daemon(for: tab)) }
            _ = MachineBrowserPages(cache: cache).waits(entry, key: key)
        }
    }
    #endif

    /// Open Locally Instead: this Mac's page in place of the not-ready page, at the waiting address; the page says it
    /// runs on this Mac. Its record then names that address (the record writer), so the tab stays local.
    func openLocally(_ key: String, machine: String, url: URL?) {
        let name = cache.pageRequests.services?.machines.machineName(machine) ?? machine
        cache.browserTabs.setNotice(RemoteStrings.browserRunsOnThisMac(name), forKey: key)
        guard let target = url ?? URL(string: BrowserNewTabPage.blankURL) else { return }
        cache.leaveAppPage(key, to: target)
    }

    /// Open on <machine>: the tab's page becomes its machine's browser page at the address it shows now.
    func openOnMachine(_ key: String, machine: String) {
        let current = cache.browsers[key]?.tab.state.url
        let record = MachineBrowserRecord(machine: machine, initialURL: current)
        guard let page = makePage(record, key: key, engine: .webkit, profile: cache.browserProfile?(key) ?? .default, asked: true) else { return }
        cache.swapPage(key, with: page)
    }

    /// A session-local tab (no daemon record) opened on a machine.
    func page(key: String, url: URL?, profile: BrowserProfileID) -> MachineBrowserPageTab? {
        guard let record = url.flatMap(MachineBrowserRecord.init(url:)),
              cache.pageRequests.services?.machines.daemon(machine: record.machine) != nil else { return nil }
        return makePage(record, key: key, engine: .webkit, profile: profile)
    }

    /// A new page's machine chip: none on a machine browser page (it runs there).
    func wireChip(_ entry: BrowserEntry, page: any BrowserTab, key: String) {
        var onMachine = page is MachineBrowserPageTab
        #if DEBUG
        onMachine = onMachine || RemoteBrowserPages.runsOnMachine(key)
        #endif
        entry.state.machineBadge = onMachine ? nil : { [weak cache] url in cache?.machineBadge?(key, url) }
    }
}

/// Another of the person's Macs' browser tabs: they load here on a click, and nothing goes back into that Mac's tab.
extension BrowserTabService {
    func writesBack(_ tab: TabModel) -> Bool { MachineUse.act.reaches(machineID: daemonForTab(tab).machineID) }

    /// The address that waits for the person's click (``askedFor(_:)``); nil for every other tab.
    func waitingURL(_ tab: TabModel) -> URL? {
        writesBack(tab) || wasOpenedHere(tab) ? nil : RemoteRelayPolicy.remoteBrowserURL(tab.url)
    }

    func askedFor(_ tab: TabModel) { openedTabs.note(tab.surface, on: daemonForTab(tab)) }
}
