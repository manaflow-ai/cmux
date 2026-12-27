import CmuxNextDaemon
import Observation

/// What the Cloud v1 pane shows, read from the account's machines.
extension ClassicCloudPaneView {
    nonisolated struct Content: Equatable, Sendable {
        nonisolated enum Load: Equatable, Sendable { case loading, loaded, failed(String) }
        var isEntitled = true
        var load = Load.loaded
        var machines: [ClassicCloudMachineRow.Machine] = []
        var creates: [ClassicCloudCreateRow.Create] = []
        /// The section's count of machines, "2/10", and what its tooltip adds: the plan's machines and shared pool in use.
        var count = "", usage = ""
        /// How many machines the plan has, in words, for a person who has none yet.
        var plan = ""
        var team = ClassicCloudHeaderView.Team()

        /// What stands in place of the list; nil: the list.
        var placeholder: ClassicCloudPlaceholderView.Content? {
            if team.isSwitching { return .init(title: ClassicCloudStrings.switchingTeams) }
            guard isEntitled else { return .init(symbol: "cloud", title: ClassicCloudStrings.needsPlan, button: ClassicCloudStrings.viewPlans) }
            guard machines.isEmpty, creates.isEmpty else { return nil }
            return switch load {
            case .loading: .init(title: ClassicCloudStrings.loadingMachines)
            case .failed(let reason): .init(symbol: "exclamationmark.triangle", title: ClassicCloudStrings.listFailed, detail: reason, button: ClassicCloudStrings.refresh, isFailure: true)
            case .loaded: .init(symbol: "cloud", title: ClassicCloudStrings.empty, detail: ClassicCloudStrings.emptyDetail, button: ClassicCloudStrings.newMachine, note: plan)
            }
        }

        /// Why the listed machines may be out of date; empty: they are not.
        var notice: String {
            guard placeholder == nil, case .failed(let reason) = load else { return "" }
            return reason
        }
    }

    /// The open tab under each machine, and the workspaces whose tabs are listed.
    @Observable final class Tabs {
        var open: [String: ClassicCloudDetailsView.Tab] = [:]
        var workspaces: Set<String> = []
    }

    static func content(of controller: ClassicCloudController, tabs: Tabs) -> Content {
        let inventory = controller.inventory, host = controller.host
        let load: Content.Load = switch inventory.load {
        case .idle, .loading: .loading
        case .loaded: .loaded
        case .failed(let error): .failed(host.errorText(error))
        }
        let shown = inventory.sessions.map(\.machineID), order = inventory.order
        let limits = (inventory.limits ?? .init()).withMachineCount(inventory.sessions.count)
        let current = host.currentWorkspace(), team = host.team(), usage = inventory.usageLines
        let machines = inventory.sessions.map { session in
            var machine = machine(session, tabs: tabs, host: host, current: current)
            machine.limits = limits
            machine.usage = usage[machine.id]
            if machine.tabs.open == .resources {
                machine.tabs.gauges.append(.init(title: ClassicCloudStrings.usageTitle, value: machine.usage ?? ClassicCloudStrings.usageUnavailable))
            }
            machine.isPinned = order.pinned.contains(machine.id)
            machine.moves = (order.canMove(machine.id, by: -1, in: shown), order.canMove(machine.id, by: 1, in: shown))
            return machine
        }
        return Content(isEntitled: inventory.isClassicEntitled, load: load, machines: machines,
                       creates: inventory.creates.map { .init(id: $0.id, name: $0.request.title, failure: $0.failure) },
                       count: limits.countText ?? (machines.isEmpty ? "" : String(machines.count)),
                       usage: [limits.machinesText, limits.poolText].compactMap(\.self).joined(separator: " · "),
                       plan: limits.savedVmLimit.map(ClassicCloudStrings.planIncludes) ?? "", team: .init(name: team.name, isSwitching: team.isSwitching))
    }

    private static func machine(_ session: ClassicCloudMachineSession, tabs: Tabs, host: ClassicCloudController.Host, current: String?) -> ClassicCloudMachineRow.Machine {
        let tab = tabs.open[session.machineID]
        let state = session.state, workspaces = state == .connected ? ClassicCloudController.workspaces(of: session) : []
        var machine = ClassicCloudMachineRow.Machine(id: session.machineID, name: session.name, state: state, workspaces: workspaces.map { workspace in
            .init(id: workspace.id, name: host.workspaceName(workspace), tabs: workspace.screens.flatMap(\.panes).flatMap { Self.tabs($0.tabs, name: host.tabName, windowTabs: host.windowTabs($0)) }, isOpen: tabs.workspaces.contains(workspace.id),
                  isCurrent: workspace.id == current, currentTab: workspace.id == current ? host.currentTab() : nil)
        })
        machine.details = session.details
        guard state == .connected else { return machine }
        let inspection = session.inspection
        machine.gauges = inspection.gauges(size: session.details.size)
        // The machine's own desktop is there to open before its helper has answered.
        let displays = session.details.isDesktop ? Set(inspection.displays + [1]).sorted() : inspection.displays
        machine.tabs = .init(open: tab, ports: inspection.ports, portsPhase: inspection.portsPhase, terminals: machine.workspaces.flatMap { workspace in
            workspace.tabs.filter { !$0.isBrowser }.map { .init(id: $0.id, name: $0.name, workspace: workspace.name, isDraggable: workspace.isCurrent, isCurrent: workspace.currentTab == $0.id) }
        }, displays: displays, displaysPhase: inspection.displaysPhase, canStartDisplay: session.details.isDesktop, isStartingDisplay: inspection.isStartingDisplay,
        gauges: tab == .resources ? machine.gauges : [], gaugesPhase: inspection.statsPhase)
        return machine
    }

    /// The terminals and browsers of one pane, in order: the machine's `tabs`, then the window's own.
    static func tabs(_ tabs: [TabModel], name: (TabModel) -> String, windowTabs: [ClassicCloudController.WindowTab]) -> [ClassicCloudMachineRow.Machine.Workspace.Tab] {
        tabs.filter { $0.kind == .pty || $0.kind == .browser }.map {
            let isBrowser = $0.kind == .browser, name = name($0)
            return .init(id: $0.id, name: name.isEmpty ? isBrowser ? ClassicCloudStrings.browser : ClassicCloudStrings.terminal : name, isBrowser: isBrowser)
        } + windowTabs.map { .init(id: $0.id, name: $0.name.isEmpty ? ClassicCloudStrings.browser : $0.name, isBrowser: true, isWindowOwn: true) }
    }
}
