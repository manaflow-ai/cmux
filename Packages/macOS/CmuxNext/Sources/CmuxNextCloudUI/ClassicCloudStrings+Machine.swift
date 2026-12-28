import Foundation

/// The words of a machine's menu, its tabs, the New Machine sheet and the network card.
nonisolated extension ClassicCloudStrings {
    static var access: String { String(localized: "cloud.classic.access", defaultValue: "Internet access", table: "Cloud", bundle: .localizedModule) }
    static var add: String { String(localized: "cloud.classic.add", defaultValue: "Add", table: "Cloud", bundle: .localizedModule) }
    static var agents: String { String(localized: "cloud.classic.agents", defaultValue: "Agents", table: "Cloud", bundle: .localizedModule) }
    static var allowDNS: String { String(localized: "cloud.classic.allowDNS", defaultValue: "Allow DNS lookups", table: "Cloud", bundle: .localizedModule) }
    static var allowDNSHelp: String { String(localized: "cloud.classic.allowDNSHelp", defaultValue: "Listed domains work without DNS. Open DNS lets tools resolve names for IP ranges, but DNS is also an outbound channel.", table: "Cloud", bundle: .localizedModule) }
    static var asleep: String { String(localized: "cloud.classic.asleep", defaultValue: "Asleep — open to wake", table: "Cloud", bundle: .localizedModule) }
    static var base: String { String(localized: "cloud.classic.base", defaultValue: "Base", table: "Cloud", bundle: .localizedModule) }
    static var browser: String { String(localized: "cloud.classic.browser", defaultValue: "Browser", table: "Cloud", bundle: .localizedModule) }
    static var cancelCreate: String { String(localized: "cloud.classic.cancelCreate", defaultValue: "Cancel Create", table: "Cloud", bundle: .localizedModule) }
    static var checkpoint: String { String(localized: "cloud.classic.checkpoint", defaultValue: "Checkpoint", table: "Cloud", bundle: .localizedModule) }
    static var checkpointing: String { String(localized: "cloud.classic.checkpointing", defaultValue: "Creating a checkpoint…", table: "Cloud", bundle: .localizedModule) }
    static var checkpointSaved: String { String(localized: "cloud.classic.checkpointSaved", defaultValue: "Checkpoint saved", table: "Cloud", bundle: .localizedModule) }
    static var cloudMachines: String { String(localized: "cloud.classic.cloudMachines", defaultValue: "Cloud Machines", table: "Cloud", bundle: .localizedModule) }
    static var copyAddress: String { String(localized: "cloud.classic.copyAddress", defaultValue: "Copy IP Address", table: "Cloud", bundle: .localizedModule) }
    static var copyError: String { String(localized: "cloud.classic.copyError", defaultValue: "Copy Error", table: "Cloud", bundle: .localizedModule) }
    static var copyLink: String { String(localized: "cloud.classic.copyLink", defaultValue: "Copy Link", table: "Cloud", bundle: .localizedModule) }
    static var copyPort: String { String(localized: "cloud.classic.copyPort", defaultValue: "Copy Port", table: "Cloud", bundle: .localizedModule) }
    static var copyPrivateURL: String { String(localized: "cloud.classic.copyPrivateAddressURL", defaultValue: "Copy Private Address URL", table: "Cloud", bundle: .localizedModule) }
    static var cpu: String { String(localized: "cloud.classic.cpu", defaultValue: "CPU", table: "Cloud", bundle: .localizedModule) }
    static var creating: String { String(localized: "cloud.classic.creating", defaultValue: "Creating…", table: "Cloud", bundle: .localizedModule) }
    static var defaultImage: String { String(localized: "cloud.classic.defaultImage", defaultValue: "Default image", table: "Cloud", bundle: .localizedModule) }
    static var deleteMenu: String { String(localized: "cloud.classic.deleteMenu", defaultValue: "Delete…", table: "Cloud", bundle: .localizedModule) }
    static var disk: String { String(localized: "cloud.classic.disk", defaultValue: "Disk", table: "Cloud", bundle: .localizedModule) }
    static var dismiss: String { String(localized: "cloud.classic.dismiss", defaultValue: "Dismiss", table: "Cloud", bundle: .localizedModule) }
    static var domains: String { String(localized: "cloud.classic.domains", defaultValue: "Domains (HTTPS)", table: "Cloud", bundle: .localizedModule) }
    static var done: String { String(localized: "cloud.classic.done", defaultValue: "Done", table: "Cloud", bundle: .localizedModule) }
    static var editAllowlist: String { String(localized: "cloud.classic.editAllowlist", defaultValue: "Edit Allowlist…", table: "Cloud", bundle: .localizedModule) }
    static var fork: String { String(localized: "cloud.classic.fork", defaultValue: "Fork", table: "Cloud", bundle: .localizedModule) }
    static var forkInherits: String { String(localized: "cloud.classic.forkInherits", defaultValue: "Size, network, and agent settings are inherited from the base machine.", table: "Cloud", bundle: .localizedModule) }
    static var gaugesFailed: String { String(localized: "cloud.classic.gaugesFailed", defaultValue: "Couldn't read the machine's resources.", table: "Cloud", bundle: .localizedModule) }
    static var increaseCPU: String { String(localized: "cloud.classic.increaseCPU", defaultValue: "Increase CPU", table: "Cloud", bundle: .localizedModule) }
    static var increaseDisk: String { String(localized: "cloud.classic.increaseDisk", defaultValue: "Increase Disk", table: "Cloud", bundle: .localizedModule) }
    static var increaseMemory: String { String(localized: "cloud.classic.increaseMemory", defaultValue: "Increase Memory", table: "Cloud", bundle: .localizedModule) }
    static var invalidPort: String { String(localized: "cloud.classic.invalidPort", defaultValue: "The port must be a number from 1 to 65535.", table: "Cloud", bundle: .localizedModule) }
    static var keepAgentsUpdated: String { String(localized: "cloud.classic.keepAgentsUpdated", defaultValue: "Keep Agents Up to Date", table: "Cloud", bundle: .localizedModule) }
    static var keepUpdated: String { String(localized: "cloud.classic.keepUpdated", defaultValue: "Keep coding agents up to date", table: "Cloud", bundle: .localizedModule) }
    static var keepUpdatedHelp: String { String(localized: "cloud.classic.keepUpdatedHelp", defaultValue: "When off, the machine keeps the agent versions it was created with.", table: "Cloud", bundle: .localizedModule) }
    static var memoryGauge: String { String(localized: "cloud.classic.memoryGauge", defaultValue: "Memory", table: "Cloud", bundle: .localizedModule) }
    static var moveDown: String { String(localized: "cloud.classic.moveDown", defaultValue: "Move Down", table: "Cloud", bundle: .localizedModule) }
    static var moveUp: String { String(localized: "cloud.classic.moveUp", defaultValue: "Move Up", table: "Cloud", bundle: .localizedModule) }
    static var network: String { String(localized: "cloud.classic.network", defaultValue: "Network", table: "Cloud", bundle: .localizedModule) }
    static var networkBlocksAgents: String { String(localized: "cloud.classic.networkBlocksAgents", defaultValue: "This network setting blocks agent updates. Allow their hosts, or updates will fail.", table: "Cloud", bundle: .localizedModule) }
    static var networkMenu: String { String(localized: "cloud.classic.networkMenu", defaultValue: "Network…", table: "Cloud", bundle: .localizedModule) }
    static var networkNotApplied: String { String(localized: "cloud.classic.networkNotApplied", defaultValue: "The network rules could not be applied to the machine.", table: "Cloud", bundle: .localizedModule) }
    static var networkSaved: String { String(localized: "cloud.classic.networkSaved", defaultValue: "Network access updated", table: "Cloud", bundle: .localizedModule) }
    static var networkUnavailable: String { String(localized: "cloud.classic.networkUnavailable", defaultValue: "Network options didn't load. The machine gets full internet access; change it later from its menu.", table: "Cloud", bundle: .localizedModule) }
    static var newDisplay: String { String(localized: "cloud.classic.newDisplay", defaultValue: "New Display", table: "Cloud", bundle: .localizedModule) }
    static var newTerminal: String { String(localized: "cloud.classic.newTerminal", defaultValue: "New Terminal", table: "Cloud", bundle: .localizedModule) }
    static var noDisplays: String { String(localized: "cloud.classic.noDisplays", defaultValue: "No displays", table: "Cloud", bundle: .localizedModule) }
    static var noPorts: String { String(localized: "cloud.classic.noPorts", defaultValue: "No ports yet", table: "Cloud", bundle: .localizedModule) }
    static var noSize: String { String(localized: "cloud.classic.noSize", defaultValue: "No machine size is available for this plan. Close this dialog and reopen it to refresh your plan.", table: "Cloud", bundle: .localizedModule) }
    static var noTerminals: String { String(localized: "cloud.classic.noTerminals", defaultValue: "No terminals", table: "Cloud", bundle: .localizedModule) }
    static var noWorkspaces: String { String(localized: "cloud.classic.noWorkspaces", defaultValue: "No workspaces yet", table: "Cloud", bundle: .localizedModule) }
    static var open: String { String(localized: "cloud.classic.open", defaultValue: "Open", table: "Cloud", bundle: .localizedModule) }
    static var openDesktop: String { String(localized: "cloud.classic.openDesktop", defaultValue: "Open Desktop", table: "Cloud", bundle: .localizedModule) }
    static var openFullClient: String { String(localized: "cloud.classic.openFullTuiClient", defaultValue: "Open Full cmux-tui Client", table: "Cloud", bundle: .localizedModule) }
    static var pin: String { String(localized: "cloud.classic.pinMachine", defaultValue: "Pin Machine", table: "Cloud", bundle: .localizedModule) }
    static var poolShortfall: String { String(localized: "cloud.classic.poolShortfall", defaultValue: "This size needs more than your plan's shared pool has free. Pause or delete a machine, or upgrade.", table: "Cloud", bundle: .localizedModule) }
    static var port: String { String(localized: "cloud.classic.port", defaultValue: "Port", table: "Cloud", bundle: .localizedModule) }
    static var portsFailed: String { String(localized: "cloud.classic.portsFailed", defaultValue: "Couldn't discover ports.", table: "Cloud", bundle: .localizedModule) }
    static var quickAdd: String { String(localized: "cloud.classic.quickAdd", defaultValue: "Quick add", table: "Cloud", bundle: .localizedModule) }
    static var ranges: String { String(localized: "cloud.classic.ranges", defaultValue: "IP ranges", table: "Cloud", bundle: .localizedModule) }
    static var readingGauges: String { String(localized: "cloud.classic.readingGauges", defaultValue: "Reading resources…", table: "Cloud", bundle: .localizedModule) }
    static var readingPorts: String { String(localized: "cloud.classic.readingPorts", defaultValue: "Discovering ports…", table: "Cloud", bundle: .localizedModule) }
    static var remove: String { String(localized: "cloud.classic.remove", defaultValue: "Remove", table: "Cloud", bundle: .localizedModule) }
    static var renameMenu: String { String(localized: "cloud.classic.renameMenu", defaultValue: "Rename…", table: "Cloud", bundle: .localizedModule) }
    static var resize: String { String(localized: "cloud.classic.resizeMachine", defaultValue: "Resize machine", table: "Cloud", bundle: .localizedModule) }
    static var resized: String { String(localized: "cloud.classic.resized", defaultValue: "Machine resized", table: "Cloud", bundle: .localizedModule) }
    static var resizing: String { String(localized: "cloud.classic.resizing", defaultValue: "Resizing…", table: "Cloud", bundle: .localizedModule) }
    static var restart: String { String(localized: "cloud.classic.restart", defaultValue: "Restart Machine", table: "Cloud", bundle: .localizedModule) }
    static var restarting: String { String(localized: "cloud.classic.restarting", defaultValue: "Restarting…", table: "Cloud", bundle: .localizedModule) }
    // retry-prompt-ok: making a machine is paid for, so a failed one is made again only when the person asks
    static var retryCreate: String { String(localized: "cloud.classic.retryCreate", defaultValue: "Retry Create", table: "Cloud", bundle: .localizedModule) }
    static var save: String { String(localized: "cloud.classic.save", defaultValue: "Save", table: "Cloud", bundle: .localizedModule) }
    static var startingDisplay: String { String(localized: "cloud.classic.startingDisplay", defaultValue: "Starting display…", table: "Cloud", bundle: .localizedModule) }
    static var status: String { String(localized: "cloud.classic.status", defaultValue: "Status", table: "Cloud", bundle: .localizedModule) }
    static var terminal: String { String(localized: "cloud.classic.terminal", defaultValue: "Terminal", table: "Cloud", bundle: .localizedModule) }
    static var unpin: String { String(localized: "cloud.classic.unpinMachine", defaultValue: "Unpin Machine", table: "Cloud", bundle: .localizedModule) }
    static var upgrade: String { String(localized: "cloud.classic.upgrade", defaultValue: "Upgrade", table: "Cloud", bundle: .localizedModule) }

    static func alreadyListed(_ entry: String) -> String { String(format: String(localized: "cloud.classic.alreadyListed", defaultValue: "“%@” is already listed.", table: "Cloud", bundle: .localizedModule), entry) }
    static func alwaysAllowed(_ hosts: String) -> String { String(format: String(localized: "cloud.classic.alwaysAllowed", defaultValue: "Always allowed: %@.", table: "Cloud", bundle: .localizedModule), hosts) }
    static func display(_ number: Int) -> String { String(format: String(localized: "cloud.classic.display", defaultValue: "Display %d", table: "Cloud", bundle: .localizedModule), number) }
    static func forkOf(_ name: String) -> String { String(format: String(localized: "cloud.classic.forkOf", defaultValue: "Fork of %@", table: "Cloud", bundle: .localizedModule), name) }
    static func gigabytes(_ size: String) -> String { String(format: String(localized: "cloud.classic.gigabytes", defaultValue: "%@ GB", table: "Cloud", bundle: .localizedModule), size) }
    static func increaseToCPUs(_ count: Int) -> String { String(format: String(localized: "cloud.classic.increaseToCPUs", defaultValue: "Increase to %d vCPUs", table: "Cloud", bundle: .localizedModule), count) }
    static func increaseToGiB(_ size: Int) -> String { String(format: String(localized: "cloud.classic.increaseToGiB", defaultValue: "Increase to %d GiB", table: "Cloud", bundle: .localizedModule), size) }
    static func invalidDomain(_ entry: String) -> String { String(format: String(localized: "cloud.classic.invalidDomain", defaultValue: "“%@” is not a valid domain name.", table: "Cloud", bundle: .localizedModule), entry) }
    static func invalidRange(_ entry: String) -> String { String(format: String(localized: "cloud.classic.invalidRange", defaultValue: "“%@” is not a valid IP range.", table: "Cloud", bundle: .localizedModule), entry) }
    static func networkFor(_ name: String) -> String { String(format: String(localized: "cloud.classic.networkFor", defaultValue: "Network for %@", table: "Cloud", bundle: .localizedModule), name) }
    static func portFailed(_ port: Int) -> String { String(format: String(localized: "cloud.classic.portFailed", defaultValue: "Couldn't open port %@.", table: "Cloud", bundle: .localizedModule), String(port)) }
    static func sizeTitle(vcpus: Int, memoryGB: Int, diskGB: Int) -> String { [sizeMemory(memoryGB), self.vcpus(vcpus), sizeDisk(diskGB)].joined(separator: " · ") }
    static func sizeDisk(_ size: Int) -> String { String(format: String(localized: "cloud.classic.sizeDisk", defaultValue: "%d GB disk", table: "Cloud", bundle: .localizedModule), size) }
    static func sizeMemory(_ size: Int) -> String { String(format: String(localized: "cloud.classic.sizeMemory", defaultValue: "%d GB RAM", table: "Cloud", bundle: .localizedModule), size) }
    static func used(_ amount: String, of: String) -> String { String(format: String(localized: "cloud.classic.used", defaultValue: "%1$@ of %2$@ GB", table: "Cloud", bundle: .localizedModule), amount, of) }
    static func vcpus(_ count: Int) -> String { String(format: String(localized: "cloud.classic.vcpus", defaultValue: "%d vCPU", table: "Cloud", bundle: .localizedModule), count) }
    static func wildcardDomain(_ entry: String) -> String { String(format: String(localized: "cloud.classic.wildcardDomain", defaultValue: "“%@”: wildcards are not supported yet. List each exact name.", table: "Cloud", bundle: .localizedModule), entry) }
    static func pool(usedVcpus: Int, vcpus: Int, usedGB: Int, memoryGB: Int) -> String { String(format: String(localized: "cloud.classic.pool", defaultValue: "%1$d of %2$d vCPUs · %3$d of %4$d GB RAM in use", table: "Cloud", bundle: .localizedModule), usedVcpus, vcpus, usedGB, memoryGB) }

    static func machinesInUse(_ count: Int) -> String {
        count == 1 ? String(localized: "cloud.classic.machinesInUseOne", defaultValue: "1 machine in use", table: "Cloud", bundle: .localizedModule)
            : String(format: String(localized: "cloud.classic.machinesInUse", defaultValue: "%d machines in use", table: "Cloud", bundle: .localizedModule), count)
    }

    static func machinesInUse(_ count: Int, of limit: Int) -> String { String(format: String(localized: "cloud.classic.machinesInUseOf", defaultValue: "%1$d of %2$d machines in use", table: "Cloud", bundle: .localizedModule), count, limit) }

    static func networkMode(_ mode: ClassicCloudNetworkPolicy.Mode) -> String {
        switch mode {
        case .full: String(localized: "cloud.classic.modeFull", defaultValue: "Full internet", table: "Cloud", bundle: .localizedModule)
        case .allowlist: String(localized: "cloud.classic.modeAllowlist", defaultValue: "Allowlist", table: "Cloud", bundle: .localizedModule)
        case .none: String(localized: "cloud.classic.modeNone", defaultValue: "No internet", table: "Cloud", bundle: .localizedModule)
        }
    }

    static func networkModeDetail(_ mode: ClassicCloudNetworkPolicy.Mode) -> String {
        switch mode {
        case .full: String(localized: "cloud.classic.modeFullDetail", defaultValue: "The machine can reach any public address.", table: "Cloud", bundle: .localizedModule)
        case .allowlist: String(localized: "cloud.classic.modeAllowlistDetail", defaultValue: "Only the domains and IP ranges you list, plus what cmux needs.", table: "Cloud", bundle: .localizedModule)
        case .none: String(localized: "cloud.classic.modeNoneDetail", defaultValue: "The machine can reach only what cmux needs.", table: "Cloud", bundle: .localizedModule)
        }
    }

    /// The state a dialog can name: one that holds until somebody acts. A passing one (starting, connecting) is the row's to show.
    static func settled(_ state: ClassicCloudMachineSession.State) -> String? {
        switch state {
        case .connected: String(localized: "cloud.classic.state.connected", defaultValue: "Connected", table: "Cloud", bundle: .localizedModule)
        case .ready: String(localized: "cloud.classic.state.ready", defaultValue: "Running", table: "Cloud", bundle: .localizedModule)
        case .paused: String(localized: "cloud.classic.state.paused", defaultValue: "Paused", table: "Cloud", bundle: .localizedModule)
        case .starting, .connecting, .failed, .unreachable: nil
        }
    }

    static func tab(_ tab: ClassicCloudDetailsView.Tab) -> String {
        switch tab {
        case .ports: String(localized: "cloud.classic.tabPorts", defaultValue: "Ports", table: "Cloud", bundle: .localizedModule)
        case .terminals: String(localized: "cloud.classic.tabTerminals", defaultValue: "Terminals", table: "Cloud", bundle: .localizedModule)
        case .displays: String(localized: "cloud.classic.tabDisplays", defaultValue: "Displays", table: "Cloud", bundle: .localizedModule)
        case .resources: String(localized: "cloud.classic.tabResources", defaultValue: "Resources", table: "Cloud", bundle: .localizedModule)
        }
    }
}
