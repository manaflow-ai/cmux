package import CmuxNextActions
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
/// Every opener (a click, a port mark, a host-side open through `LinkRouter.openTerminalLink`) reaches the App's
/// `LinkOpener.openWeb`, which asks ``route(_:sourceTab:holder:adopting:)`` and opens with ``open(_:from:background:)``;
/// a page bound to another computer is made by ``open(_:machine:from:background:)``.
@MainActor
package final class MachineLinks {
    /// Opens `url` beside `host` as a link of tab `sourceTab` (nil: the pane's shown tab) opens (the App's link opener),
    /// adopting `page` when one was made for it; false when nothing took it.
    package typealias Open = @MainActor (_ url: URL, _ host: any ChatMachineSignInHost, _ sourceTab: String?, _ page: (any BrowserTab)?,
                                         _ background: Bool, _ profile: String?) -> Bool
    /// The computer new work beside tab `tab` of a pane homed on `home` starts on: the App's one resolver of every
    /// create without its own target (`RemoteTerminalService.origin(of:home:)`, remote-spaces-DESIGN.md D3, S13).
    package typealias Origin = @MainActor (_ tab: TabModel?, _ home: DaemonService) -> WorkOrigin

    let localhost: RemoteLocalhostService
    /// The ports terminals' programs listen on, the tabs' port marks.
    package let ports: TerminalPortMarks
    private let chromiumUnavailable: @MainActor () -> String?
    /// The person's New Tab page in Chromium, for a new tab made with no address.
    private let newTabPage: @MainActor () -> URL?
    private let newPage: @MainActor (BrowserTabConfiguration) async throws -> any BrowserTab
    private let openLink: Open
    private let origin: Origin?
    let refuse: @MainActor (String) -> Void
    /// Re-makes tab `key`'s Chromium page in the store its route names now and loads the URL there.
    let reroute: @MainActor (_ key: String, _ url: URL?) -> Void
    /// The omnibar menu's item target, kept while the menu can still send.
    var menuTarget: AnyObject?

    package init(localhost: RemoteLocalhostService, chromiumUnavailable: @escaping @MainActor () -> String?,
                 newTabPage: @escaping @MainActor () -> URL?, signIn: ChatMachineSignInTab, open: @escaping Open,
                 refuse: @escaping @MainActor (String) -> Void, reroute: @escaping @MainActor (String, URL?) -> Void,
                 origin: Origin? = nil) {
        self.localhost = localhost
        self.ports = TerminalPortMarks(machines: localhost.machines)
        self.chromiumUnavailable = chromiumUnavailable
        self.newTabPage = newTabPage
        self.newPage = signIn.makePage
        self.openLink = open
        self.origin = origin
        self.refuse = refuse
        self.reroute = reroute
    }

    // MARK: Which computer

    /// The computer of the program in tab `tab`: a remote-object tab (a remote terminal, or a chat whose conversation runs
    /// on another session, beside This Mac's terminals in a mixed workspace) runs on its own session's machine (nil while
    /// that machine is not connected); any other tab (a terminal, a chat) on the tree that holds it.
    package func daemon(ofProgramIn tab: TabModel) -> DaemonService? {
        guard let session = remoteSession(of: tab) else { return localhost.machines.daemon(forTab: tab) }
        return localhost.machines.daemons.first { $0.connection != nil && $0.identity?.sessionID?.lowercased() == session }
    }

    /// The session tab `tab`'s program runs on when that is not the tree holding the tab: a remote terminal's, or a chat
    /// reference's (`RemoteObjectKind.conversation`, as `RemoteTerminalService.origin` reads it); nil for any other tab.
    private func remoteSession(of tab: TabModel) -> String? {
        guard let ref = tab.remote, tab.kind == .remoteTerminal || ref.kind == .conversation else { return nil }
        if tab.kind != .remoteTerminal, ref.sessionID == localhost.machines.daemon(forTab: tab).identity?.sessionID?.lowercased() { return nil }
        return ref.sessionID
    }

    /// The machine id whose localhost browser tab `tab` reaches: its binding's, else its tree's ("" for an approval
    /// tab of this Mac's callback, which no link reuses).
    package func machine(ofBrowserTab tab: TabModel) -> String {
        if let binding = localhost.boundTabs[tab.id] { return binding.machine ?? "" }
        return localhost.machines.daemon(forTab: tab).machineID
    }

    /// Where web link `url`, printed by tab `source` (nil: unknown, the holder's) and opened beside a pane of daemon
    /// `holder`'s tree, opens. A link of a program of the holder's computer is a plain tab of that tree in the
    /// person's engine, which keeps that computer (``RemoteLocalhostService/expectTab(_:machine:)``). A link of another
    /// computer's program is a tab bound to that computer, in Chromium from its first page: a WebKit tab has no
    /// loopback guard and cannot be re-made in Chromium when it later navigates to localhost. A loopback page that
    /// computer cannot serve here is refused with the cause; it never falls back to this Mac's localhost. Any web link
    /// selects a tab beside the pane that already shows it for the same computer.
    package func route(_ url: URL, source: TabModel?, holder: DaemonService) -> LinkRoute {
        let printer: DaemonService? = source.map(daemon(ofProgramIn:)) ?? holder
        let remote = printer.map { !$0.isLocal } ?? true
        let url = remote ? LoopbackHost.normalizedRemoteClickURL(url) : url
        let loopback = LoopbackHost(url: url)?.isLoopback == true
        let web = ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        guard let printer else {
            let name = source?.remote?.sessionName ?? ""
            return loopback ? .refuse(url, LinkMachineStrings.notConnected(name)) : LinkRoute(url: url, plan: .holder(record: nil), machine: nil, reuses: web)
        }
        let unavailable = chromiumUnavailable()
        if remote, loopback, let unavailable { return .refuse(url, unavailable) }
        let program = source.map { $0.kind != .browser } ?? false
        let cef = remote && loopback ? CmuxNextDaemon.BrowserEngine.cef.rawValue : nil
        guard web, printer.machineID != holder.machineID else {
            return LinkRoute(url: url, engine: cef, plan: .holder(record: program && web ? printer.machineID : nil), machine: printer.machineID, reuses: web)
        }
        // Chromium cannot open a page: a page off loopback opens in the holder's tree as before, unbound.
        if unavailable != nil { return LinkRoute(url: url, plan: .holder(record: nil), machine: holder.machineID, reuses: true) }
        if remote, loopback, let refusal = self.refusal(printer, workspace: source.flatMap { holder.store.workspace(holdingTab: $0.id)?.id }) {
            return .refuse(url, refusal)
        }
        return LinkRoute(url: url, engine: CmuxNextDaemon.BrowserEngine.cef.rawValue, plan: .bind(printer.machineID),
                         machine: printer.machineID, reuses: true)
    }

    /// Why a Chromium tab cannot reach connected daemon `daemon`'s localhost for workspace `workspace` (nil: the
    /// default), or nil when it can: that computer needs an update, or the person turned its localhost off.
    func refusal(_ daemon: DaemonService, workspace: String?) -> String? {
        switch localhost.route(daemon: daemon, workspace: workspace, engine: .cef) {
        case .thisMacInstead(let name, .updateMachine): LinkMachineStrings.needsUpdate(name)
        case .thisMacInstead(let name, .turnedOff): LinkMachineStrings.turnedOff(name)
        case .thisMac, .machine, .thisMacInstead(_, .webKit): nil
        }
    }

    /// ``route(_:source:holder:)`` for a link opened beside a pane of `holder`'s tree from tab `sourceTab` (a tab id,
    /// nil: unknown). A page already made for the tab (`adopting`: a sign-in page, a bound child page) keeps its own
    /// route: it opens as given.
    package func route(_ url: URL, sourceTab: String?, holder: DaemonService, adopting: Bool) -> LinkRoute {
        guard !adopting else { return LinkRoute(url: url, plan: .holder(record: nil), machine: nil) }
        return route(url, source: sourceTab.flatMap(localhost.tab(id:)), holder: holder)
    }

    /// `url` as the computer of tab `source`'s program reads it, when that computer is not this Mac and `url` is its
    /// localhost: such a link opens only in a cmux browser tab, through that computer's forward, never in this Mac's
    /// browser or an app of this Mac. Nil for every other link.
    package func remoteLoopback(_ url: URL, sourceTab: String?) -> URL? {
        guard let source = sourceTab.flatMap(localhost.tab(id:)) else { return nil }
        guard remoteSession(of: source) != nil || daemon(ofProgramIn: source)?.isLocal == false else { return nil }
        let url = LoopbackHost.normalizedRemoteClickURL(url)
        return LoopbackHost(url: url)?.isLoopback == true ? url : nil
    }

    // MARK: Open

    /// Opens `route` beside `host`: nil for a plain tab of the holder's tree (the caller opens it as before), else
    /// whether the open started (a refusal is shown and answers false).
    package func open(_ route: LinkRoute, from host: any ChatMachineSignInHost, background: Bool) -> Bool? {
        switch route.plan {
        case .holder(let record):
            if let record { localhost.expectTab(route.url, machine: record) }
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
            return openLink(url, host, nil, page, background, profile.wire)
        }
    }

    /// Makes a Chromium page for `url` (nil: the person's New Tab page) in machine `machine`'s store and hands it to
    /// `adopt`, which places it; the tab that adopts it is bound to `machine` (``RemoteLocalhostService/adoptPage(_:key:)``).
    /// False when the machine is gone or Chromium cannot open a page, with the cause shown; a page nothing adopted closes.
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
        let base = BrowserTabConfiguration(profile: profile, navigationGuard: .exceptCloudDesktop), url = url ?? newTabPage()
        // task-owner: one machine-bound page made and handed to `adopt`; ends once handed over or closed.
        Task { [weak self] in
            guard let self else { return }
            guard let configuration = await configuration(url, daemon: daemon, base: base) else {
                let name = localhost.machineName(of: daemon)
                return refuse(refusal(daemon, workspace: nil) ?? (daemon.connection == nil ? LinkMachineStrings.notConnected(name) : LinkMachineStrings.unreachable(name)))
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

    /// Opens tab `tab`'s port (its port mark's address) beside `host` as a Cmd-click on its printed address does, the
    /// tab as the link's source; refused when its terminal shows no listening port. The port mark's click and Open Port
    /// in Browser (`terminal.openPort`: palette, CLI, MCP) both come here.
    @discardableResult
    package func openPort(of tab: TabModel, from host: any ChatMachineSignInHost) -> Bool {
        guard let mark = ports.mark(for: tab) else {
            refuse(LinkMachineStrings.noPort)
            return false
        }
        return openLink(mark.url, host, tab.id, nil, false, nil)
    }

    /// Binds Open Port in Browser (`terminal.openPort`) to the tab `target` names (the targeted or focused tab and the
    /// pane that shows it). Until the app's action catalog has the row (the app FFI re-pin after its step A) the bind
    /// does nothing and the port mark's click is the only way in.
    package func bindOpenPort(into registry: ActionRegistry, target: @escaping @MainActor (ActionInvocation) -> (host: any ChatMachineSignInHost, tab: TabModel)?) {
        registry.bindEffect("terminal.openPort", effect: { [weak self] invocation in
            guard let self, let found = target(invocation) else { return .done }
            openPort(of: found.tab, from: found.host)
            return .done
        })
    }

    // MARK: New tab

    /// A new browser tab beside `host` (of `holder`'s tree) made from tab `source` (the focused pane's selected tab) of
    /// another computer's terminal or chat: it takes that computer, its page made in that computer's store (the
    /// person's New Tab page when `url` is nil) before `adopt` places it. False when the tab is its tree's (the caller
    /// opens it as before), also for a WebKit tab, which cannot reach another computer's localhost.
    package func newTab(_ url: URL?, engine: String?, source: TabModel?, holder: DaemonService, profile: BrowserProfileID,
                        adopt: @escaping @MainActor (any BrowserTab) -> Bool) -> Bool {
        // A tab of a computer not connected or not known gets no tab, never one of the pane's own computer instead (D3).
        if let source, source.kind != .browser {
            switch origin?(source, holder) {
            case .notConnected(let name)?: refuse(LinkMachineStrings.notConnected(name)); return true
            case .unknown?: refuse(LinkMachineStrings.computerUnknown); return true
            default: break
            }
        }
        guard engine != CmuxNextDaemon.BrowserEngine.webkit.rawValue, let machine = newTabMachine(source: source, holder: holder) else { return false }
        makePage(url, machine: machine, profile: profile, adopt: adopt)
        return true
    }

    /// The computer a new browser tab made from tab `source` (the focused pane's) of `holder`'s tree takes: a
    /// terminal's or chat's computer (the App's one resolver, ``Origin``, when given), or the machine a bound browser
    /// tab reaches; nil keeps the tab its tree's (the workspace's home), which is the same computer and no other
    /// computer shows in the workspace.
    package func newTabMachine(source: TabModel?, holder: DaemonService) -> String? {
        guard let source else { return nil }
        let machine: String?
        if source.kind == .browser {
            machine = localhost.boundTabs[source.id]?.machine
        } else if let origin {
            machine = origin(source, holder).remote?.daemon.machineID
        } else {
            machine = daemon(ofProgramIn: source)?.machineID
        }
        // A Cloud browser's machine (`cloud-v2:`) has its own opener; its new tabs stay as they are.
        guard let machine, !machine.hasPrefix(RemoteLocalhostService.proxyMachinePrefix),
              machine != holder.machineID else { return nil }
        return machine
    }
}
