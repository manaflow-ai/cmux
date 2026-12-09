package import AppKit
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
package import Foundation

extension MachineLinks {
    /// The omnibar computer chip's rows for browser tab `key` showing `url`: one per computer of its workspace (its
    /// tree's, each remote terminal's, each other tab's) and This Mac, the current one checked. A pick re-makes the
    /// page in that computer's store (``switchTab(_:to:url:)``). Empty for a tab with one choice, a sign-in approval
    /// tab or a Cloud browser tab (whose chip has its own menu).
    package func menuItems(forTab key: String, url: URL?) -> [NSMenuItem] {
        guard let tab = localhost.tab(id: key), !localhost.isSignInApprovalTab(key) else { return [] }
        let current = machine(ofBrowserTab: tab)
        guard !current.hasPrefix(RemoteLocalhostService.proxyMachinePrefix) else { return [] }
        let ids = computers(around: tab)
        guard ids.count > 1 else { return [] }
        let engine: BrowserEngineKind = tab.browserEngine == "cef" ? .cef : .webkit
        var blocked: Set<String> = []
        var items: [NSMenuItem] = []
        let header = NSMenuItem(title: LinkMachineStrings.menuHeader, action: nil, keyEquivalent: "")
        header.isEnabled = false
        items.append(header)
        let target = MachineMenuTarget { [weak self] id in self?.switchTab(key, to: id, url: url) }
        for id in ids {
            guard let daemon = localhost.machines.daemon(machine: id) else { continue }
            let name = daemon.isLocal ? LinkMachineStrings.menuThisMac : localhost.machineName(of: daemon)
            let item = NSMenuItem(title: name, action: #selector(MachineMenuTarget.choose(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = id
            item.state = id == current ? .on : .off
            if let reason = whyNot(daemon, engine: engine) {
                blocked.insert(id)
                item.toolTip = reason
            }
            items.append(item)
        }
        target.blocked = blocked
        menuTarget = target
        return items
    }

    /// The omnibar computer chip's menu of browser tab `key` showing `url`: ``menuItems(forTab:url:)``, then `then`
    /// (Open on <machine>) after a separator; nil when it would be empty.
    package func badgeMenu(forTab key: String, url: URL?, then item: NSMenuItem?) -> NSMenu? {
        let menu = NSMenu()
        menuItems(forTab: key, url: url).forEach(menu.addItem)
        if let item {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(item)
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// Tab `key` reaches daemon machine `machine`'s localhost from now on (kept across relaunches); its page is made
    /// again in that machine's store at `url`, so no cookie or storage of one machine's pages reaches another's.
    package func switchTab(_ key: String, to machine: String, url: URL?) {
        guard localhost.tab(id: key) != nil, !localhost.isSignInApprovalTab(key) else { return }
        localhost.bind(key, binding: RemoteLocalhostService.SignInBinding(machine: machine))
        reroute(key, url)
    }

    /// This Mac, `tab`'s tree's machine, then each other connected machine its workspace shows, each once.
    private func computers(around tab: TabModel) -> [String] {
        let holder = localhost.machines.daemon(forTab: tab)
        var ids = [localhost.machines.local.machineID, holder.machineID]
        for other in holder.store.tabs(inWorkspaceHolding: tab.id) ?? [] {
            if other.kind == .remoteTerminal || other.remote?.kind == .conversation, let daemon = daemon(ofProgramIn: other) { ids.append(daemon.machineID) }
            if other.kind == .browser, let bound = localhost.boundTabs[other.id]?.machine,
               !bound.hasPrefix(RemoteLocalhostService.proxyMachinePrefix) { ids.append(bound) }
        }
        var seen: Set<String> = []
        return ids.filter { seen.insert($0).inserted }
    }

    /// Why a tab cannot reach `daemon`'s localhost in `engine` now (an update, the person's setting, WebKit).
    private func whyNot(_ daemon: DaemonService, engine: BrowserEngineKind) -> String? {
        guard !daemon.isLocal else { return nil }
        switch localhost.route(daemon: daemon, workspace: nil, engine: engine) {
        case .thisMac, .machine:
            return nil
        case .thisMacInstead(let name, .updateMachine):
            return RemoteLocalhostStrings.helpUpdate(name)
        case .thisMacInstead(_, .turnedOff):
            return RemoteLocalhostStrings.helpTurnedOff
        case .thisMacInstead(let name, .webKit):
            return RemoteLocalhostStrings.helpWebKit(name)
        }
    }
}

/// The omnibar computer menu's item target: a pick of an allowed row tells its owner.
@MainActor
final class MachineMenuTarget: NSObject, NSMenuItemValidation {
    private let pick: @MainActor (String) -> Void
    var blocked: Set<String> = []

    init(pick: @escaping @MainActor (String) -> Void) {
        self.pick = pick
    }

    @objc func choose(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, !blocked.contains(id) else { return }
        pick(id)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let id = menuItem.representedObject as? String else { return false }
        return !blocked.contains(id)
    }
}
