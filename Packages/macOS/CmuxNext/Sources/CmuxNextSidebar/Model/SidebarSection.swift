public import Foundation

/// A top-level sidebar section: the pinned area or one machine.
public nonisolated enum SectionID: Hashable, Sendable {
    case pinned
    case machine(MachineID)
    /// A sidebar document section that is not a machine's (Pinned, a
    /// custom section), listed by the list: its document section id.
    case custom(String)
}

/// A sidebar document section the list draws (sidebar-v2): Pinned or a
/// custom section, with its title when it shows one (Pinned shows none).
public nonisolated struct SidebarCustomSection: Hashable, Sendable {
    public var id: String
    public var title: String?
    public var showsTitle: Bool
    /// The document band that owns this section. Projection customization
    /// reorders only inside this band, preserving fixed app/sidebar regions.
    public var region: SidebarRegion

    public init(id: String, title: String? = nil, showsTitle: Bool = false, region: SidebarRegion = .middle) {
        self.id = id
        self.title = title
        self.showsTitle = showsTitle
        self.region = region
    }
}

/// Machine metadata for a machine section header.
public nonisolated struct SidebarMachine: Hashable, Sendable {
    /// Raw values are the `sidebar_bridge` rules' words.
    public nonisolated enum Kind: String, Hashable, Sendable {
        case local
        case cloud
        case ssh
        /// A paired server's Chief brain session (`ServerReach`).
        case server
    }

    /// Raw values are the `sidebar_bridge` rules' words.
    public nonisolated enum Status: String, Hashable, Sendable {
        case connected
        case connecting
        /// The link to the machine dropped (sleep, a network drop or
        /// change) and redials on its own; its programs keep running.
        case reconnecting
        case offline
        /// Connected, but the machine's cmux-tui lacks features this app
        /// uses; they stay off until the machine is updated.
        case updateAvailable
        /// The machine's cmux-tui is too old for this app; nothing connects
        /// until the machine is updated.
        case updateRequired
        /// cmux-tui is missing on the machine (or does not run there).
        case installRequired
        /// cmux-tui is being installed on the machine.
        case installing
        /// SSH refused the key, or the host key is not trusted.
        case authFailed
        /// The network cannot reach the machine; retried on network change.
        case unreachable
        /// The machine answers, but its cmux-tui did not start (or the
        /// remote command failed); the detail carries its error.
        case failed
        /// A Cloud machine that ran lost its link or had it revoked; a
        /// click connects it again. The detail carries why.
        case disconnected
        /// A Cloud machine its owner (or a caller) paused; resumes on attach.
        case paused
        /// A Cloud machine the idle auto-pause parked; resumes on attach.
        case pausedIdle
        /// A Cloud machine whose pause cmux Cloud accepted and has not finished.
        case pausing
        /// A Cloud machine whose resume cmux Cloud accepted and has not finished.
        case resuming
        /// A Cloud machine whose delete cmux Cloud accepted and has not finished.
        case deleting

        /// The machine cannot connect until the person acts (sign-in,
        /// network, install or update). In one list its workspaces' rows say
        /// the status to VoiceOver and an expanded row's meta line names it
        /// (cx-mdo0); no header or status row shows.
        public var needsAttention: Bool {
            switch self {
            case .authFailed, .unreachable, .installRequired, .updateRequired, .failed, .disconnected: true
            case .connected, .connecting, .reconnecting, .offline, .updateAvailable, .installing, .paused, .pausedIdle,
                 .pausing, .resuming, .deleting: false
            }
        }
    }

    public var id: MachineID
    public var name: String
    public var kind: Kind
    public var status: Status
    /// A Classic VM's header is also its entry point before it has a live workspace.
    public var isClassicCloud = false
    /// A machine that runs and that this Mac has not connected to: its header draws its name alone, never as down.
    public var isUnopened = false
    /// A verified macOS device in the device hub; nil for Linux or an unresolved machine.
    public var screenDeviceID: String?
    /// A known Mac stays visible while offline, with its screen action disabled.
    public var screenAvailable = true
    /// This Mac shares its screen now (`HubDevice.macScreenShared`): the row on screen and the headers draw the
    /// sharing badge at rest. Always false for other machines.
    public var screenShared = false
    /// Tooltip for the header: why an update is needed and what it enables.
    public var detail: String?
    /// The machine's own icon (`session-icon-v1`, from the home session
    /// registry), drawn in place of its kind's symbol; nil draws the symbol.
    public var icon: WorkspaceIcon?
    /// A Cloud machine's rate, running time and the account's machine cap,
    /// shown in the header's tooltip (`Cost.lines`); nil for machines
    /// that bill nothing.
    public var cost: Cost?
    /// Automatic recovery (`SidebarPlaceholderGrace.holdingConnectingLabels`): keep the cached
    /// rows without a connection label until a state that needs the person arrives.
    public var holdsStatusLabel = false

    /// The header's screen control, one rule for its hover button and its right-click rows: Share on
    /// This Mac; View screen on Cloud machines and authenticated Mac devices. SSH and server rows need
    /// the daemon's screen identity before offering View screen (a joined Linux machine's is its cmux-rd
    /// host's device, `remote_host/linux_screen.rs`).
    public var screenAction: SidebarIntent? {
        switch kind {
        case .local: .shareScreen(id)
        case .cloud: isClassicCloud ? nil : .viewScreen(id)
        case .ssh, .server: screenDeviceID == nil ? nil : .viewScreen(id)
        }
    }

    /// Whether ``screenAction`` can run now: a known Mac's View screen waits for its screen device to be online.
    public var screenActionEnabled: Bool {
        switch kind {
        case .local, .cloud: true
        case .ssh, .server: screenAvailable
        }
    }

    public init(id: MachineID, name: String, kind: Kind, status: Status = .connected, detail: String? = nil,
                icon: WorkspaceIcon? = nil, cost: Cost? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.status = status
        self.detail = detail
        self.icon = icon
        self.cost = cost
    }

    /// What a Cloud machine costs, from server facts only: the rate of its
    /// size and when it last started. The estimate is rate x time running.
    public nonisolated struct Cost: Hashable, Sendable {
        /// The account's machine cap, from the plan (never from the machine list).
        public nonisolated enum Cap: Hashable, Sendable {
            /// The plan has no cap (the server's `null`).
            case uncapped(running: Int)
            case capped(running: Int, max: Int)
            /// The plan's cap is zero: no machine may run.
            case closed

            /// The cap the server's `maxActiveVms` names: nil is no cap, zero is closed.
            public init(maxActiveVms: Int?, running: Int) {
                switch maxActiveVms {
                case nil: self = .uncapped(running: running)
                case let max? where max <= 0: self = .closed
                case let max?: self = .capped(running: running, max: max)
                }
            }
        }

        /// US dollars per running hour; nil when the server has no rate for the size.
        public var hourlyRateUsd: Double?
        /// When the machine last started; nil while it is paused.
        public var runningSince: Date?
        public var cap: Cap?

        public init(hourlyRateUsd: Double?, runningSince: Date?, cap: Cap?) {
            self.hourlyRateUsd = hourlyRateUsd
            self.runningSince = runningSince
            self.cap = cap
        }

        /// Seconds running at `now`; nil while paused.
        public func runningSeconds(now: Date) -> TimeInterval? {
            runningSince.map { max(0, now.timeIntervalSince($0)) }
        }

        /// What this run has cost so far at `now`: nil while paused or without a rate.
        public func estimatedCostUsd(now: Date) -> Double? {
            guard let rate = hourlyRateUsd, let seconds = runningSeconds(now: now) else { return nil }
            return rate * seconds / 3600
        }
    }
}

/// A top-level section.
public nonisolated struct SidebarSection: Identifiable, Hashable, Sendable {
    public nonisolated enum Kind: Hashable, Sendable {
        /// Favorites. Holds loose workspaces from any machine; no groups.
        case pinned
        case machine(SidebarMachine)
        /// A document section (Pinned, custom) the list draws; any item may sit in it.
        case custom(SidebarCustomSection)
    }

    public var kind: Kind
    public var isCollapsed: Bool
    public var nodes: [SidebarNode]
    /// A machine section made a remote group (remote-groups-DESIGN.md slice 4).
    public var isHostGroup = false
    /// The remote group draws as one sidebar group (``wrappedAsHostGroup()``), not under a section header.
    public var drawsAsGroup = false

    public init(kind: Kind, isCollapsed: Bool = false, nodes: [SidebarNode]) {
        self.kind = kind
        self.isCollapsed = isCollapsed
        self.nodes = nodes
        isHostGroup = machine?.isClassicCloud == true
    }

    public var id: SectionID {
        switch kind {
        case .pinned: .pinned
        case let .machine(machine): .machine(machine.id)
        case let .custom(custom): .custom(custom.id)
        }
    }

    /// A document section (Pinned, custom) the list draws; never saved in the window's snapshot.
    public var isDocSection: Bool {
        if case .custom = kind { true } else { false }
    }

    /// A document section of the top region (Pinned): a band above the list. The rows after it follow its last row by
    /// the row spacing whatever that row is (`SidebarLayout.make`); a section of another region keeps its section gap.
    public var isTopBand: Bool {
        if case let .custom(custom) = kind { custom.region == .top } else { false }
    }

    public var machine: SidebarMachine? {
        if case let .machine(machine) = kind { return machine }
        return nil
    }

    /// Every workspace in this section, in visual order.
    public var workspaces: [SidebarWorkspace] {
        // A single group already holds the complete workspace array.
        if nodes.count == 1 { return nodes[0].workspaces }
        return nodes.flatMap(\.workspaces)
    }

    /// The ids of `among` that `sections` list: one walk of the rows, no set of every listed workspace (the sidebar
    /// pass asks only about its pending rows' ids).
    public static func listed(_ among: Set<String>, in sections: [SidebarSection]) -> Set<String> {
        var listed = Set<String>()
        guard !among.isEmpty else { return listed }
        for section in sections {
            for node in section.nodes {
                switch node {
                case let .workspace(ws):
                    if among.contains(ws.id.rawValue) {
                        listed.insert(ws.id.rawValue)
                        if listed.count == among.count { return listed }
                    }
                case let .group(group):
                    for ws in group.workspaces where among.contains(ws.id.rawValue) {
                        listed.insert(ws.id.rawValue)
                        if listed.count == among.count { return listed }
                    }
                case .item: break
                }
            }
        }
        return listed
    }

    /// How many machine sections `sections` hold. With one, its header (when
    /// shown) is the list's "Projects" title, not the machine's, and draws
    /// no machine icon (`SidebarRow.titlesProjects`).
    public static func machineCount(_ sections: [SidebarSection]) -> Int {
        sections.reduce(0) { $0 + ($1.machine == nil ? 0 : 1) }
    }
}
