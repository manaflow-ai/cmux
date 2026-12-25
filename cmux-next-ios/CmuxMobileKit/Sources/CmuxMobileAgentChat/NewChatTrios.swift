import CmuxAgentBrands
import CmuxMobileModel
import Observation

/// The agents each Mac's New Agent Chat buttons show as their trio mark (``AgentTrioMark``): the
/// person's up to three most used agents, from the Mac's catalog (acpmux `newChatTrio`, through
/// ``AgentCatalog/newChatAgents``). A launch fills it from each Mac's catalog kept on disk
/// (`AgentCatalogCache`), so the buttons show the Mac's trio at once; every catalog the Mac answers
/// since replaces it. Views read it in `body`, so a new answer redraws them.
@MainActor
@Observable
public final class NewChatTrios {
    /// The app's one store (sign-out empties it).
    public static let shared = NewChatTrios()

    /// Each Mac's trio, by Mac id; empty: the Mac says show none.
    private var byMac: [String: [String]] = [:]
    /// The trio of the Mac that answered last, for a button that names no Mac.
    private var latest: [String]?

    public init() {}

    /// The trio New Agent Chat on `mac` shows (nil: the Mac that answered last): the Mac's own,
    /// else ``AgentTrio/placeholder`` while no catalog was read. Empty: show no trio, keep the
    /// button's glyph.
    public func agents(mac: String?) -> [String] {
        if let mac, let agents = byMac[mac] { return agents }
        return latest ?? AgentTrio.placeholder
    }

    /// The Mac answered `catalog`: its trio from now on.
    public func note(_ catalog: AgentCatalog, mac: String) {
        note(trio: catalog.newChatAgents, mac: mac)
    }

    /// The Mac's trio alone (`_acpmux/harnesses_changed {newChatTrio}`), at most three, most used first.
    public func note(trio: [String], mac: String) {
        let agents = Array(trio.prefix(3))
        latest = agents
        guard byMac[mac] != agents else { return }
        byMac[mac] = agents
    }

    /// A catalog kept from an earlier run: the Mac's trio until it answers, unless it already did.
    public func seed(_ catalog: AgentCatalog, mac: String) {
        guard byMac[mac] == nil else { return }
        let agents = catalog.newChatAgents
        byMac[mac] = agents
        if latest == nil { latest = agents }
    }

    /// Sign-out: no account's trios stay.
    public func removeAll() {
        byMac = [:]
        latest = nil
    }
}
