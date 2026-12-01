import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextHomeEngine
import Foundation
import os

extension AgentTabStore {
    /// ``AgentPaneHostKind`` of `record` with this store's hosts, this Mac's former ones included for a tab its own tree lists.
    func hostKind(_ record: AgentSessionRef, listedHere: Bool) -> AgentPaneHostKind {
        AgentPaneHostKind(record, localHost: localHost, chiefHost: chiefHost, listedHere: listedHere, formerLocalHosts: resolveFormerLocalHosts())
    }

    /// The machine tab `key`'s chat runs on when that is another machine: the tab's pane attaches
    /// there (``view(for:)``'s `.remote`), through the daemon whose tree lists it. Nil for a chat on
    /// this Mac or its Chief home, whichever tree lists the tab: the composer strip's machine link
    /// and its Reconnect name this machine.
    func remoteMachineID(of key: String, machine: String? = nil) -> String? {
        let scoped = tabKey(key, machine: machine)
        guard let (record, _) = record(for: scoped), let daemon = daemon(for: scoped), !daemon.isLocal, hostKind(record, listedHere: false) == .remote else { return nil }
        return daemon.machineID
    }

    /// The pane host of a Chief subagent tab whose record names `host` (`chief:<home id>`). The Chief
    /// engine port is pending: every Chief tab uses this Mac's host.
    func chiefTabHost(_ host: String) -> (any AgentPaneHostProviding)? {
        if host == chiefHost, let chiefPaneHost { return chiefPaneHost }
        return localSessionHost ?? self.host
    }
}

/// This app's Chief home as an agent tab host: `chief:<home id>`. The Chief engine port is pending,
/// so no Chief daemon starts here: the Chief's tabs use this Mac's host and the log says so.
struct ChiefHomeAcpmux {
    /// Every Chief home's agent tab host starts with it: `chief:<home id>`.
    nonisolated static let hostPrefix = ChiefHome.tabHostPrefix
    /// What the app reports where it supervised the Chief daemon before.
    nonisolated static let pendingStatus = "Chief engine port pending"
    let host: String
    let paneHost: any AgentPaneHostProviding
    let localRouter: @Sendable (any AgentPaneHostProviding) -> any AgentPaneHostProviding

    /// - Parameter local: this Mac's pane host, which the Chief's tabs use until the engine port lands.
    init(home: ChiefHome, local: any AgentPaneHostProviding) {
        host = Self.host(muxHome: home.muxHome)
        paneHost = local
        localRouter = { $0 }
        Logger(subsystem: "com.cmuxterm.app.next", category: "chief").info("\(Self.pendingStatus, privacy: .public)")
    }

    /// `chief:<home id>` of the Chief home `muxHome` (``ChiefHome/tabHost(muxHome:)``).
    nonisolated static func host(muxHome: URL) -> String {
        ChiefHome.tabHost(muxHome: muxHome)
    }
}
