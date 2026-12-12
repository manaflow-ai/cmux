public import CmuxNextDaemon

/// Per-tab agent state the app's tab content cache owns: tabs an agent drove, surfaces an
/// agent opened (claimed when their tab arrives), browser splits an agent asked for (by their
/// new pane), and tabs where the person allowed agents despite extension access
/// (plans/cmux-next/passwords.md, section 3.4). Everything for a tab ends when the tab closes.
public struct TabAgentMarks {
    public var tabs: Set<String> = []
    /// Tabs an agent opened (their surface or split was an agent's): hidden and idle, their pages are discarded
    /// even with no `browser.hibernation` written (`HibernationPlanner.agentPageMinutes`). Ends with the tab.
    public var opened: Set<String> = []
    public var surfaces: Set<SurfaceID> = []
    public var extensionOverrides: Set<String> = []
    /// The agent session that last drove each tab (RFD 0125 D5: every agent visit names its session), by tab key.
    public var sessions: [String: String] = [:]
    /// The session of an agent that opened a surface, until its tab claims it.
    private var surfaceSessions: [SurfaceID: String] = [:]
    /// Tabs whose page mounted with no mark yet, by surface: an agent's mark that lands after the page
    /// (`mark(surface:session:)`) still makes the tab `opened` (cmux#76601). Ends with the tab.
    private var unmarked: [SurfaceID: String] = [:]
    /// Marked panes, each with the surfaces it has claimed so far.
    private var panes: [String: Set<SurfaceID>] = [:]
    /// Agents' split tabs a reply named before they mounted, by machine and surface: a surface number is
    /// only unique on its own daemon, so another machine's tab with the same number never takes the mark.
    private var settled: Set<String> = []

    public init() {}

    public mutating func forget(_ key: String) {
        unmarked = unmarked.filter { $0.value != key }
        tabs.remove(key)
        opened.remove(key)
        extensionOverrides.remove(key)
        sessions.removeValue(forKey: key)
    }

    /// An agent (session `session`, when the request named one) drove tab `key`: its visits name that session from here on.
    public mutating func mark(tab key: String, session: String?) {
        tabs.insert(key)
        if let session { sessions[key] = session }
    }

    /// An agent opened `surface` (its tab is the agent's when it arrives, ``claim(surface:key:pane:machine:hasPage:createdBy:)``),
    /// for agent session `session` when the request named one. When the tab's page already mounted unmarked,
    /// the tab is `opened` now, as a claim with its page made would have (its first agent call rebuilds that
    /// page); the answer is that tab's key.
    @discardableResult
    public mutating func mark(surface: SurfaceID, session: String?) -> String? {
        if let key = unmarked.removeValue(forKey: surface) {
            opened.insert(key)
            return key
        }
        surfaces.insert(surface)
        if let session { surfaceSessions[surface] = session }
        return nil
    }

    /// A browser split an agent asked for (Insert New at a divider from the CLI, MCP or a script), by
    /// the new pane's client-minted id (`pane_<32 hex>`) on `machine`: the split's stand-in tab and
    /// then the daemon's tab both show in that pane before any reply names a surface, so the mark
    /// claims both pages before they exist. Until the reply (``settle(pane:machine:surface:)``) it marks
    /// every new tab of the pane, so a tab the person opens there first can only lose saved-password
    /// fill, never take the mark from the agent's tab (review of #37733).
    public mutating func mark(pane: String, machine: String) { panes[Self.paneKey(machine, pane)] = [] }

    /// The daemon answered the split marked for `pane`: `surface` is the agent's tab (nil ends the mark with
    /// no tab). The pane mark ends; a tab of `surface` on `machine` that has not claimed it yet is marked when it mounts.
    /// A split that failed with no answer keeps its pane mark: the daemon may have made the pane anyway, and
    /// a pane id is minted once, so the mark costs one set entry and only ever marks that pane's tabs.
    public mutating func settle(pane: String, machine: String, surface: SurfaceID?) {
        guard let claimed = panes.removeValue(forKey: Self.paneKey(machine, pane)) else { return }
        if let surface, !claimed.contains(surface) { settled.insert(Self.surfaceKey(machine, surface)) }
    }

    /// Tab `key` (surface `surface`, in pane `pane` of `machine`) is about to get a page: it is an agent's
    /// when an agent opened its surface or asked for its split, or when the daemon says an agent or a script
    /// made it (`createdBy`, the tab's `extra.created_by`: `cmux tab create browser`, MCP; cmux#76601), and it
    /// has no page yet (`hasPage`). A tab the person made (kind `person`, an unknown kind, or no record) never is.
    public mutating func claim(surface: SurfaceID, key: String, pane: String?, machine: String, hasPage: Bool,
                               createdBy: WorkspaceCreator? = nil) {
        let paneKey = pane.map { Self.paneKey(machine, $0) }
        let byPane = paneKey.map { panes[$0] != nil } ?? false
        let bySettledSplit = settled.remove(Self.surfaceKey(machine, surface)) != nil
        let bySurface = surfaces.remove(surface) != nil
        let byCreator = Self.madeByAgent(createdBy)
        let session = surfaceSessions.removeValue(forKey: surface) ?? (byCreator ? createdBy?.session : nil)
        // The agent opened it even when its page already exists (the agent's first call rebuilds that page).
        if bySurface || bySettledSplit || byCreator { opened.insert(key) } else if !byPane, !opened.contains(key) { unmarked[surface] = key }
        guard bySurface || bySettledSplit || byPane || byCreator, !hasPage else { return }
        if byPane, let paneKey { panes[paneKey]?.insert(surface) }
        tabs.insert(key)
        if let session { sessions[key] = session }
    }

    /// An agent or a script made the tab, by the daemon's record of its creator.
    static func madeByAgent(_ creator: WorkspaceCreator?) -> Bool {
        switch creator?.kind {
        case .agent?, .script?: true
        case .person?, .other?, nil: false
        }
    }

    private static func paneKey(_ machine: String, _ pane: String) -> String { machine + "\u{1F}" + pane }
    private static func surfaceKey(_ machine: String, _ surface: SurfaceID) -> String { machine + "\u{1F}" + String(surface.rawValue) }
}
