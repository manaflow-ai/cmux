public import CmuxNextCompat
public import CmuxNextBrowserCore
public import CmuxNextDaemon
import CmuxNextRemoteLocalhost
public import Foundation

extension RemoteLocalhostService {
    /// Tab strip badge for a browser tab: `.cloud` for Cloud-bound or Cloud-workspace tabs on any URL, `.text` for SSH
    /// or fallback warnings, or `.none`.
    public enum TabStripBadge: Equatable, Sendable {
        case none
        case cloud(machineID: String, help: String)
        case text(text: String, help: String)
    }

    /// Configuration for a newly created page bound to `daemon` (before its tab exists): loopback URLs start directly
    /// on the machine's derived proxy store, while blank and non-loopback URLs start in the profile store guarded with
    /// `.noLoopback` so any later localhost navigation routes through `daemon`. Nil if `daemon` cannot forward loopback
    /// right now (remote localhost off or machine update needed) or proxy setup fails.
    public func boundConfiguration(for daemon: any RemoteLocalhostDaemon, url: URL?, base: BrowserTabConfiguration) async -> BrowserTabConfiguration? {
        var configuration = base
        configuration.initialURL = url
        if let url, LoopbackHost(url: url)?.isLoopback == true {
            guard case .machine(let name) = route(daemon: daemon, workspace: nil, engine: .cef) else { return nil }
            return await derivedConfiguration(configuration, daemon: daemon, name: name)
        }
        configuration.navigationGuard = .noLoopback
        return configuration
    }

    /// Inherits a plain machine binding (never a sign-in callback) from `openerTabID` onto `childTabID`.
    @discardableResult
    public func inheritBinding(from openerTabID: String, to childTabID: String) -> Bool {
        guard boundTabs[childTabID] == nil, let opener = boundTabs[openerTabID],
              opener.callback == nil, let machine = opener.machine else { return false }
        bind(childTabID, binding: SignInBinding(machine: machine))
        return true
    }

    /// Hover tooltip text naming the machine whose localhost a browser tab reaches.
    public func machineHelp(for machineName: String) -> String { RemoteLocalhostStrings.helpMachine(machineName) }

    /// Computes the tab strip badge for browser `tab` (Cloud browser tabs show `.cloud` on blank, web and loopback URLs).
    public func tabStripBadge(for tab: TabModel, url: URL?, engine: BrowserEngineKind,
                              known: (daemon: any RemoteLocalhostDaemon, workspace: String?)? = nil,
                              isCloudMachine: (String) -> Bool) -> TabStripBadge {
        let fallback = badge(for: tab, url: url, engine: engine, known: known)
        let daemon = known?.daemon ?? machines.remoteDaemon(forTab: tab)
        let cloudID = boundMachine(ofTab: tab.id).flatMap { isCloudMachine($0) || isProxyMachine($0) ? $0 : nil }
            ?? (isCloudMachine(daemon.machineID) ? daemon.machineID : nil)
        // A Cloud v2 machine that carries only its own ports (an older control plane or machine): a public page of
        // its tab loads from this Mac, so that page does not wear the cloud mark.
        if let cloudID, isProxyMachine(cloudID), !proxyMachineCarriesEveryHost(cloudID),
           let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), LoopbackHost(url: url)?.isLoopback != true {
            return fallback.map { .text(text: $0.text, help: $0.help) } ?? .none
        }
        if let cloudID, case .machine(let name) = route(for: tab, engine: engine, url: url, known: known) {
            return .cloud(machineID: cloudID, help: fallback?.help ?? machineHelp(for: name))
        }
        return fallback.map { .text(text: $0.text, help: $0.help) } ?? .none
    }

    /// Whether a tab strip `.text` badge says this Mac (its tab draws the Mac glyph, any other the computer, cmux#76980).
    public static func badgeIsThisMac(_ text: String) -> Bool { text == RemoteLocalhostStrings.thisMac }

    /// Computes the omnibar loopback chip for tab `key`: nil for Cloud browser tabs (which show only the cloud icon in
    /// the tab strip, cmux#57249); SSH/remote Mac browser tabs keep their chip.
    public func omnibarBadge(for key: String, url: URL?, engine: BrowserEngineKind? = nil, fallbackMachineID: String?,
                             isCloudMachine: (String) -> Bool) -> (text: String, help: String)? {
        guard let tab = tab(id: key) else { return nil }
        let kind: BrowserEngineKind = engine ?? (tab.browserEngine == "cef" ? .cef : .webkit)
        let target = boundMachine(ofTab: key) ?? fallbackMachineID
        if let target, isCloudMachine(target) || isProxyMachine(target), case .machine = route(for: tab, engine: kind, url: url) { return nil }
        return badge(for: tab, url: url, engine: kind)
    }
}
