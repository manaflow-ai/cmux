package import CmuxNextBrowser
package import CmuxNextDaemon
package import CmuxNextDaemonService
import CmuxNextRemoteLocalhost
package import Foundation

/// Opens web pages on the computer of the program that printed them (Lawrence 2026-12-09): a terminal's link
/// reaches that terminal's computer and a chat's link the chat's computer, never the workspace's or the Space's, so
/// one workspace can hold tabs of several computers. The computer is kept with the tab
/// (``RemoteLocalhostService/bind(_:binding:)``, across relaunches), and no page can change it: only the clicked
/// tab's own record (the tree that holds it, its remote terminal's session) and the person's own menu choice decide.
///
/// The one entry point for every opener (a click, a port mark, a host-side open): ``open(_:machine:from:background:)``.
@MainActor
package final class MachineLinks {
    /// Places `page` (made for `url`) beside `host` as a link opens, adopting it; false when nothing took it.
    package typealias Place = @MainActor (_ url: URL, _ page: any BrowserTab, _ host: any ChatMachineSignInHost,
                                          _ background: Bool, _ profile: String?) -> Bool

    let localhost: RemoteLocalhostService
    private let chromiumUnavailable: @MainActor () -> String?
    private let newPage: @MainActor (BrowserTabConfiguration) async throws -> any BrowserTab
    private let place: Place
    let refuse: @MainActor (String) -> Void
    /// Re-makes tab `key`'s Chromium page in the store its route names now and loads the URL there.
    let reroute: @MainActor (_ key: String, _ url: URL?) -> Void
    /// The omnibar menu's item target, kept while the menu can still send.
    var menuTarget: AnyObject?

    package init(localhost: RemoteLocalhostService, chromiumUnavailable: @escaping @MainActor () -> String?,
                 makePage: @escaping @MainActor (BrowserTabConfiguration) async throws -> any BrowserTab,
                 place: @escaping Place, refuse: @escaping @MainActor (String) -> Void,
                 reroute: @escaping @MainActor (String, URL?) -> Void) {
        self.localhost = localhost
        self.chromiumUnavailable = chromiumUnavailable
        self.newPage = makePage
        self.place = place
        self.refuse = refuse
        self.reroute = reroute
    }

    // MARK: Which computer

    /// The computer of the program in tab `tab`: a remote-terminal tab's terminal runs on its own session's machine
    /// (nil while that machine is not connected); any other tab (a terminal, a chat) on the tree that holds it.
    package func daemon(ofProgramIn tab: TabModel) -> DaemonService? {
        guard tab.kind == .remoteTerminal, let session = tab.remote?.sessionID else { return localhost.machines.daemon(forTab: tab) }
        return localhost.machines.daemons.first { $0.connection != nil && $0.identity?.sessionID?.lowercased() == session }
    }

    /// The machine id whose localhost browser tab `tab` reaches: its binding's, else its tree's ("" for an approval
    /// tab of this Mac's callback, which no link reuses).
    package func machine(ofBrowserTab tab: TabModel) -> String {
        if let binding = localhost.boundTabs[tab.id] { return binding.machine ?? "" }
        return localhost.machines.daemon(forTab: tab).machineID
    }

    /// Whether the workspace of `holder`'s tree that holds tab `source` shows programs or pages of a computer other
    /// than `holder`'s: a remote terminal of another session, or a browser tab bound elsewhere.
    func isMixed(holder: DaemonService, source: TabModel?) -> Bool {
        guard let source, let tabs = holder.store.tabs(inWorkspaceHolding: source.id) else { return false }
        let own = holder.identity?.sessionID?.lowercased()
        return tabs.contains { tab in
            if tab.kind == .remoteTerminal { return tab.remote?.sessionID != own }
            return tab.kind == .browser && localhost.boundTabs[tab.id]?.machine.map { $0 != holder.machineID } == true
        }
    }

    /// Where web link `url`, printed by tab `source` (nil: unknown, the holder's) and opened beside a pane of daemon
    /// `holder`'s tree, opens. A loopback page of a remote program opens in Chromium (WebKit cannot forward), else is
    /// refused: it never falls back to this Mac's localhost. A plain tab of the holder's tree is kept where it is the
    /// right computer and the workspace has no other: there the pane behaves as before.
    package func route(_ url: URL, source: TabModel?, holder: DaemonService) -> LinkRoute {
        let printer: DaemonService? = source.map(daemon(ofProgramIn:)) ?? holder
        let remote = printer.map { !$0.isLocal } ?? true
        let url = remote ? LoopbackHost.normalizedRemoteClickURL(url) : url
        let loopback = LoopbackHost(url: url)?.isLoopback == true
        let web = ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        guard let printer else {
            let name = source?.remote?.sessionName ?? ""
            return loopback ? .refuse(url, LinkMachineStrings.notConnected(name)) : LinkRoute(url: url, plan: .holder, machine: holder.machineID)
        }
        let unavailable = chromiumUnavailable()
        if remote, loopback, let unavailable { return .refuse(url, unavailable) }
        let cef = remote && loopback ? CmuxNextDaemon.BrowserEngine.cef.rawValue : nil
        let mixed = loopback && isMixed(holder: holder, source: source)
        let here = LinkRoute(url: url, engine: cef, plan: .holder, machine: printer.machineID, reuses: loopback && (remote || mixed))
        guard web, printer.machineID != holder.machineID || mixed else { return here }
        if let unavailable { return printer.machineID == holder.machineID || !loopback ? here : .refuse(url, unavailable) }
        if remote, loopback {
            let workspace = source.flatMap { holder.store.workspace(holdingTab: $0.id)?.id }
            switch localhost.route(daemon: printer, workspace: workspace, engine: .cef) {
            case .thisMacInstead(let name, .updateMachine):
                return .refuse(url, RemoteLocalhostStrings.helpUpdate(name))
            case .thisMacInstead(_, .turnedOff):
                // The person turned that computer's localhost off for this workspace: this Mac's, said by its chip.
                let local = localhost.machines.local.machineID
                return LinkRoute(url: url, plan: holder.isLocal ? .holder : .bind(local), machine: local, reuses: true)
            default:
                break
            }
        }
        return LinkRoute(url: url, engine: CmuxNextDaemon.BrowserEngine.cef.rawValue, plan: .bind(printer.machineID),
                         machine: printer.machineID, reuses: loopback)
    }

    /// ``route(_:source:holder:)`` for a link opened beside a pane of `holder`'s tree from tab `sourceTab` (a tab id,
    /// nil: unknown). A page already made for the tab (`adopting`: a sign-in page, a bound child page) keeps its own
    /// route: it opens as given.
    package func route(_ url: URL, sourceTab: String?, holder: DaemonService, adopting: Bool) -> LinkRoute {
        guard !adopting else { return LinkRoute(url: url, plan: .holder, machine: nil) }
        return route(url, source: sourceTab.flatMap(localhost.tab(id:)), holder: holder)
    }

    /// `url` as the computer of tab `source`'s program reads it, when that computer is not this Mac and `url` is its
    /// localhost: such a link opens only in a cmux browser tab, through that computer's forward, never in this Mac's
    /// browser or an app of this Mac. Nil for every other link.
    package func remoteLoopback(_ url: URL, sourceTab: String?) -> URL? {
        guard let source = sourceTab.flatMap(localhost.tab(id:)) else { return nil }
        guard source.kind == .remoteTerminal || daemon(ofProgramIn: source)?.isLocal == false else { return nil }
        let url = LoopbackHost.normalizedRemoteClickURL(url)
        return LoopbackHost(url: url)?.isLoopback == true ? url : nil
    }

    // MARK: Open

    /// Opens `route` beside `host`: nil for a plain tab of the holder's tree (the caller opens it as before), else
    /// whether the open started (a refusal is shown and answers false).
    package func open(_ route: LinkRoute, from host: any ChatMachineSignInHost, background: Bool) -> Bool? {
        switch route.plan {
        case .holder:
            return nil
        case .refuse(let text):
            refuse(text)
            return false
        case .bind(let machine):
            return open(route.url, machine: machine, from: host, background: background)
        }
    }

    /// Opens `url` in a new browser tab beside `host` whose localhost is daemon machine `machine`'s (`local` for this
    /// Mac), placed where a link of `host` opens (the pane on its right, else a new split). The page is made in that
    /// machine's store before any tab shows it, so it never loads anything in another store. False when it cannot.
    @discardableResult
    package func open(_ url: URL, machine: String, from host: any ChatMachineSignInHost, background: Bool) -> Bool {
        let profile = host.signInProfile()
        return makePage(url, machine: machine, profile: profile.engine) { [weak self, weak host] page in
            guard let self, let host else { return false }
            return place(url, page, host, background, profile.wire)
        }
    }

    /// Makes a Chromium page for `url` in machine `machine`'s store and hands it to `adopt`, which places it; the tab
    /// that adopts it is bound to `machine` (``RemoteLocalhostService/adoptPage(_:key:)``). False when the machine is
    /// gone or Chromium cannot open a page; a page nothing adopted closes.
    @discardableResult
    package func makePage(_ url: URL?, machine: String, profile: BrowserProfileID,
                          adopt: @escaping @MainActor (any BrowserTab) -> Bool) -> Bool {
        if let reason = chromiumUnavailable() {
            refuse(reason)
            return false
        }
        guard let daemon = localhost.machines.daemon(machine: machine) else {
            refuse(LinkMachineStrings.notConnected(localhost.machines.machineBadge(machine) ?? machine))
            return false
        }
        let base = BrowserTabConfiguration(profile: profile, navigationGuard: .exceptCloudDesktop)
        // task-owner: one machine-bound page made and handed to `adopt`; ends once handed over or closed.
        Task { [weak self] in
            guard let self else { return }
            guard let configuration = await configuration(url, daemon: daemon, base: base) else {
                return refuse(LinkMachineStrings.notConnected(localhost.machineName(of: daemon)))
            }
            let page: any BrowserTab
            do {
                page = try await newPage(configuration)
            } catch {
                return refuse(String(describing: error))
            }
            localhost.expectPage(page, machine: machine)
            if !adopt(page) { page.close() }
        }
        return true
    }

    /// `base` loading `url` in `daemon`'s store: this Mac's profile store for this Mac (when its tabs reach this
    /// Mac), else the machine's derived store for a loopback page and the profile store kept off loopback otherwise.
    private func configuration(_ url: URL?, daemon: DaemonService, base: BrowserTabConfiguration) async -> BrowserTabConfiguration? {
        guard daemon.isLocal, case .thisMac = localhost.route(daemon: daemon, workspace: nil, engine: .cef) else {
            return await localhost.boundConfiguration(for: daemon, url: url, base: base)
        }
        var configuration = base
        configuration.initialURL = url
        return configuration
    }

    // MARK: New tab

    /// The computer a new browser tab made from tab `source` (the focused pane's) of `holder`'s tree takes: a
    /// terminal's or chat's computer, or the machine a bound browser tab reaches; nil keeps the tab its tree's (the
    /// workspace's home), which is the same computer and no other computer shows in the workspace.
    package func newTabMachine(source: TabModel?, holder: DaemonService) -> String? {
        guard let source else { return nil }
        let machine: String?
        if source.kind == .browser {
            machine = localhost.boundTabs[source.id]?.machine
        } else {
            machine = daemon(ofProgramIn: source)?.machineID
        }
        // A Cloud browser's machine (`cloud-v2:`) has its own opener; its new tabs stay as they are.
        guard let machine, !machine.hasPrefix(RemoteLocalhostService.proxyMachinePrefix),
              machine != holder.machineID || isMixed(holder: holder, source: source) else { return nil }
        return machine
    }
}
