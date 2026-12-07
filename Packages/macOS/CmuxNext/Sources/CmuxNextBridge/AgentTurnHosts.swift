import CmuxNextCompat
import Observation

/// The hosts whose chats have their facts in an ``AgentTurnStateStore``: this Mac's acpmux and the mirrored ones.
///
/// Each host has its own observed cell (`ObservedMap`): a chat's title, state or timeline asks only whether its own
/// host is fed here, so a host that starts or stops being fed wakes the readers of that host's chats and no other.
/// They read the store's whole `localHost` and `mirroredHosts` before, and one write of either (a Chief home's acpmux
/// starting, the kept faces restored at launch) made every workspace's chat titles stale at once.
///
/// The whole values stay readable, each observed as one value, for the few readers that need them. Every write
/// compares first: a write of the same value notifies nobody.
@Observable @MainActor
final class AgentTurnHosts {
    /// Whether each host is fed here, by host; a host that is not has no value.
    @ObservationIgnored private let fed = ObservedMap<String, Bool>()
    private(set) var local: String?
    private(set) var mirrored: Set<String> = []

    /// Whether a chat of `host` has its facts here; observes `host` only.
    func feeds(_ host: String) -> Bool { fed[host] == true }

    /// Whether the host changed. Only the store's ``AgentTurnStateStore/localHost`` writes it (below), which
    /// says so to the sidebar's rows.
    fileprivate func setLocal(_ host: String?) -> Bool {
        guard host != local else { return false }
        let old = local
        local = host
        if let old, !mirrored.contains(old) { fed[old] = nil }
        if let host { fed[host] = true }
        return true
    }

    /// Whether the hosts changed. Only the store's ``AgentTurnStateStore/mirroredHosts`` writes it (below).
    fileprivate func setMirrored(_ hosts: Set<String>) -> Bool {
        guard hosts != mirrored else { return false }
        let old = mirrored
        mirrored = hosts
        for host in old.subtracting(hosts) where host != local { fed[host] = nil }
        for host in hosts.subtracting(old) { fed[host] = true }
        return true
    }
}

extension AgentTurnStateStore {
    /// `install:<id>` of this Mac; a chat tab of another host has no state
    /// here (its acpmux runs elsewhere).
    public var localHost: String? {
        get { hosts.local }
        set { if hosts.setLocal(newValue) { hostsChanged() } }
    }

    /// The hosts of other acpmux daemons on this Mac whose watch also feeds this store (the
    /// Chief home's `chief:<id>`, where the Chief runs its subagents): their chat tabs read
    /// their titles and states here as this Mac's do.
    public var mirroredHosts: Set<String> {
        get { hosts.mirrored }
        set { if hosts.setMirrored(newValue) { hostsChanged() } }
    }

    /// Whether a chat of `host` has its facts here (this Mac's or a mirrored acpmux's); observes `host` only.
    func feeds(_ host: String) -> Bool { hosts.feeds(host) }
}
