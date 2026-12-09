import CmuxNextDaemon
package import CmuxNextDaemonService
package import Foundation

/// Links of terminals and chats keep their computer on the tab they open (``MachineLinks``), also when that computer
/// is the one of the tree that holds the tab: such a "home" binding changes nothing while the tab stays in its tree
/// (the tab routes as any tab there, the person's per-workspace choice and Open Desktop included) and keeps the
/// computer when the tab moves to another computer's tree.
extension RemoteLocalhostService {
    /// Tab `tab`'s binding, nil when it has none or when its binding is a home binding (its tree's computer, no
    /// sign-in callback). `daemon`: the tree's daemon when the caller has it.
    func binding(of tab: TabModel, daemon: DaemonService? = nil) -> SignInBinding? {
        guard let binding = boundTabs[tab.id] else { return nil }
        guard binding.callback == nil, let machine = binding.machine else { return binding }
        return machine == (daemon ?? machines.daemon(forTab: tab)).machineID ? nil : binding
    }

    /// The machine tab `id` is bound to (``adoptPage(_:key:)``), if any: none for a home binding.
    public func boundMachine(ofTab id: String) -> String? {
        guard let binding = boundTabs[id] else { return nil }
        guard binding.callback == nil, let tab = tab(id: id) else { return binding.machine }
        return self.binding(of: tab)?.machine
    }

    /// The next browser tab of daemon machine `machine`'s tree that shows `url` within ``expectedTabWindow`` takes
    /// a home binding to `machine` (``adoptTab(_:)``). Only home bindings come from here: the tab's own tree decides
    /// which tab can take it, so a page that opens the same address cannot move a tab to another computer.
    package func expectTab(_ url: URL, machine: String) {
        let now = ContinuousClock.now
        expectedTabs = expectedTabs.filter { $0.until > now } + [(url, machine, now + Self.expectedTabWindow)]
    }

    static let expectedTabWindow: Duration = .seconds(30)

    /// A page shown as tab `key` (installed, or moved from its stand-in to the daemon's tab): it takes the home
    /// binding ``expectTab(_:machine:)`` asked for when it is a browser tab of that machine's tree showing that page.
    func adoptTab(_ key: String) {
        guard boundTabs[key] == nil, let tab = tab(id: key), tab.kind == .browser,
              let shown = tab.url.flatMap(URL.init(string:)) else { return }
        let now = ContinuousClock.now, tree = machines.daemon(forTab: tab).machineID
        guard let index = expectedTabs.firstIndex(where: { $0.until > now && $0.machine == tree && Self.samePage($0.url, shown) }) else { return }
        let machine = expectedTabs.remove(at: index).machine
        bind(key, binding: SignInBinding(machine: machine))
    }

    /// Scheme, host, port, path (a trailing slash aside) and query equal.
    static func samePage(_ a: URL, _ b: URL) -> Bool {
        func key(_ url: URL) -> String {
            let path = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
            return [url.scheme?.lowercased(), url.host?.lowercased(), url.port.map(String.init), path, url.query].map { $0 ?? "" }.joined(separator: "\u{1}")
        }
        return key(a) == key(b)
    }

    // MARK: Workspaces of several computers

    /// Whether the workspace of `holder`'s tree that holds tab `id` shows programs or pages of a computer other than
    /// `holder`'s: a remote terminal or chat of another session, or a browser tab bound elsewhere.
    package func isMixed(holder: DaemonService, tab id: String) -> Bool {
        guard let tabs = holder.store.tabs(inWorkspaceHolding: id) else { return false }
        let own = holder.identity?.sessionID?.lowercased()
        return tabs.contains { tab in
            if tab.kind == .remoteTerminal || tab.remote?.kind == .conversation { return tab.remote?.sessionID != own }
            return tab.kind == .browser && boundTabs[tab.id]?.machine.map { $0 != holder.machineID } == true
        }
    }

    /// The "this Mac" chip of a browser tab whose localhost is this Mac: shown when the tab's workspace holds another
    /// computer, or the tab sits in another computer's tree, decided when the chip draws, so a workspace that gains a
    /// remote terminal later names every tab's computer.
    func localChip(for tab: TabModel, daemon: DaemonService?) -> (text: String, help: String)? {
        let holder = daemon ?? machines.daemon(forTab: tab)
        return !holder.isLocal || isMixed(holder: holder, tab: tab.id) ? (RemoteLocalhostStrings.thisMac, LinkMachineStrings.helpThisMacBound) : nil
    }
}
