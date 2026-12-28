import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextWakeups
import Foundation

/// What a machine's row, menu and tabs do in the Cloud v1 pane.
extension ClassicCloudController {
    /// Runs one press on machine `id`. A failure is a toast named after the machine.
    func run(_ action: ClassicCloudMachineRow.Action, on id: String) async {
        guard let session = inventory.sessions[key: id] else { return }
        switch action {
        case .fold, .tab, .toggle, .refreshTabs: break // the pane's own
        case .open: await openReporting(id)
        case .newWorkspace: await openReporting(id, create: true)
        case .show(let workspace): show(workspace: workspace, on: id)
        case .showTab(let tab): host.showTab(tab, id)
        case .newTerminal: await reporting(id) { try await newTerminal(session) }
        case .newTerminalIn(let workspace): await reporting(id) { try await newTerminal(session, in: workspace) }
        case .perform(let action, let target): await perform(action, target, on: session)
        case .newDisplay:
            await reporting(id) { if let number = try await session.inspection.startDisplay() { show(try await page(ofDisplay: number, session)) } }
        case .display(let number, let place): await reporting(id) { show(try await page(ofDisplay: number, session), in: place) }
        case .copyDisplayLink(let number): await reporting(id) { try await self.copyLink { try await page(ofDisplay: number, session) } }
        case .pause: await pause(session)
        case .rename: await rename(session)
        case .delete: await delete(session)
        case .refresh: await refresh(session)
        case .pin(let pins): inventory.reorder { order, _ in if pins { order.pinned.insert(id) } else { order.pinned.remove(id) } }
        case .move(let step): inventory.reorder { $0.move(id, by: step, in: $1) }
        case .place(let index): inventory.reorder { $0.place(id, before: index, in: $1) }
        case .copy(let text): copy(text)
        case .openPort(let port, let place): await reporting(id) { show(try await session.inspection.forward(port), in: place) }
        case .copyPortLink(let port): await reporting(id) { try await self.copyLink { try await session.inspection.forward(port) } }
        case .desktop: await reporting(id) { show(try await desktopPage(session)) }
        case .fullClient: await reporting(id) { try await openFullClient(session) }
        case .network: await reporting(id) { try await editNetwork(session) }
        case .status: await reporting(id) { try await showStatus(session) }
        case .fork: await make(.init(source: .init(id: id, name: session.name)))
        case .restart:
            await reporting(id) { vms in
                toast(session.name, ClassicCloudStrings.restarting)
                try await vms.restart(id)
                session.disconnect(stage: "ready")
            }
        case .checkpoint:
            await reporting(id) { vms in
                toast(session.name, ClassicCloudStrings.checkpointing)
                let saved = try await vms.checkpoint(id, key: UUID().uuidString)
                CloudPresenter.show(ClassicCloudStrings.checkpointSaved, saved ?? "", copyable: saved != nil, in: host.window())
            }
        case .resize(let step):
            await reporting(id) { vms in
                toast(session.name, ClassicCloudStrings.resizing)
                try await vms.resize(id, step)
                toast(session.name, ClassicCloudStrings.resized)
                await inventory.reload()?.value
            }
        case .keepAgentsUpdated(let keeps):
            await reporting(id) { vms in
                try await vms.keepAgentsUpdated(id, keeps)
                await inventory.reload()?.value
            }
        }
    }

    /// ``reporting(_:_:)`` with the account's calls; a machine whose account is gone is refused.
    private func reporting(_ id: String, _ work: (CloudClassicVMs) async throws -> Void) async {
        await reporting(id) {
            guard let vms = inventory.vms else { throw Self.gone }
            try await work(vms)
        }
    }

    private func refresh(_ session: ClassicCloudMachineSession) async {
        session.forgetFailure()
        await inventory.reload()?.value
        guard session.state == .connected else { return }
        await session.inspection.readPorts()
        await session.inspection.readStats()
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Copies the link `make` answers, unless the person copied something else while it was on its way.
    private func copyLink(_ make: () async throws -> URL) async throws {
        try await Self.deliver(unlessChanged: { NSPasteboard.general.changeCount }, make) { copy($0.absoluteString) }
    }

    /// Hands `deliver` what `make` answers, unless `mark` moved on meanwhile.
    static func deliver<Value>(unlessChanged mark: () -> Int, _ make: () async throws -> Value, to deliver: (Value) -> Void) async throws {
        let before = mark(), value = try await make()
        if mark() == before { deliver(value) }
    }

    /// Opens a page of the machine where the person asked for it.
    private func show(_ page: URL, in place: ClassicCloudPlace = .browser) {
        guard place != .browser, let open = host.openPage else { return host.openURL(page) }
        open(page, place)
    }

    /// The app's own action on a workspace or tab of a machine. A close that ends terminals asks first, as classic did:
    /// the machine's daemon keeps nothing to bring back, so the app has no undo for it.
    private func perform(_ action: ActionID, _ target: ClassicCloudMachineRow.Target, on session: ClassicCloudMachineSession) async {
        var action = action, name: String?
        if action == "renameWorkspace" || action == "renameTab" {
            guard let asked = await askName(target, of: session) else { return }
            // An empty name is Clear's: the tab goes by its own title again.
            if asked.isEmpty { action = "palette.clearTabName" } else { name = asked }
        } else if let question = closeQuestion(action, target, of: session) {
            guard let window = host.window() else { return }
            let answer = await CmuxDialogCenter.shared.present(question, in: .window(window))
            guard answer.button == Self.closeButton, inventory.sessions[key: session.machineID] === session else { return }
        }
        switch target {
        case .workspace(let workspace): host.perform(action, ActionTargetRef(kind: .workspace, id: workspace), name, session.machineID)
        case .tab(let tab): host.perform(action, ActionTargetRef(kind: .tab, id: tab), name, session.machineID)
        }
    }

    /// The new name, as classic asked for it: in the pane's own dialog, for a workspace or tab of any machine, shown or not.
    /// Nil: nothing to change; empty: the tab's own title again.
    private func askName(_ target: ClassicCloudMachineRow.Target, of session: ClassicCloudMachineSession) async -> String? {
        guard let window = host.window() else { return nil }
        let workspaces = Self.workspaces(of: session), current: String, clears: Bool
        switch target {
        case .workspace(let id):
            guard let workspace = workspaces.first(where: { $0.id == id }) else { return nil }
            (current, clears) = (host.workspaceName(workspace), false)
        case .tab(let id):
            guard let tab = workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first(where: { $0.id == id }) else { return nil }
            (current, clears) = (host.tabName(tab), true)
        }
        let answer = await CmuxDialogCenter.shared.present(Self.nameQuestion(current, clears: clears), in: .window(window))
        guard inventory.sessions[key: session.machineID] === session else { return nil }
        return Self.newName(answer.button, answer.values["name"]?.text, from: current)
    }

    static func nameQuestion(_ current: String, clears: Bool) -> CmuxDialogSpec {
        let clear = clears ? [CmuxDialogButton(id: clearButton, title: ClassicCloudStrings.clearName, role: .normal)] : []
        return CmuxDialogSpec(title: ClassicCloudStrings.renameTitle(current), fields: [.text("name", initial: current, label: ClassicCloudStrings.name)],
                              buttons: [.cancel(CloudStrings.cancel)] + clear + [CmuxDialogButton(id: renameButton, title: ClassicCloudStrings.rename, role: .default)],
                              leadsWithIcon: false, identifier: "cmux.dialog.cloud.classic.renameItem")
    }

    static let renameButton = "rename", clearButton = "clear"

    /// What ``nameQuestion(_:clears:)``'s answer asks for: a blank or unchanged name changes nothing.
    static func newName(_ button: String?, _ text: String?, from current: String) -> String? {
        if button == clearButton { return "" }
        let name = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return button == renameButton && !name.isEmpty && name != current ? name : nil
    }

    private func closeQuestion(_ action: ActionID, _ target: ClassicCloudMachineRow.Target, of session: ClassicCloudMachineSession) -> CmuxDialogSpec? {
        let workspaces = Self.workspaces(of: session)
        switch (action, target) {
        case ("closeWorkspace", .workspace(let id)):
            guard let workspace = workspaces.first(where: { $0.id == id }) else { return nil }
            let terminals = workspace.screens.flatMap(\.panes).flatMap(\.tabs).count { $0.kind == .pty }
            return Self.closeQuestion(workspace: host.workspaceName(workspace), terminals: terminals)
        case ("closeTab", .tab(let id)):
            guard let tab = workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first(where: { $0.id == id }), tab.kind == .pty else { return nil }
            let name = host.tabName(tab)
            return Self.closeQuestion(terminal: name.isEmpty ? ClassicCloudStrings.terminal : name)
        default: return nil
        }
    }

    static let closeButton = "close"

    /// What closing a workspace asks; nil: it holds no terminal, and closes at once.
    static func closeQuestion(workspace name: String, terminals: Int) -> CmuxDialogSpec? {
        guard terminals > 0 else { return nil }
        return closeQuestion(ClassicCloudStrings.closeWorkspaceTitle(name), terminals == 1 ? ClassicCloudStrings.closeWorkspaceOne : ClassicCloudStrings.closeWorkspaceOther,
                             verb: ClassicCloudStrings.closeConfirm, identifier: "cmux.dialog.cloud.classic.closeWorkspace")
    }

    static func closeQuestion(terminal name: String) -> CmuxDialogSpec {
        closeQuestion(ClassicCloudStrings.killTerminalTitle(name), ClassicCloudStrings.killTerminalBody, verb: ClassicCloudStrings.killConfirm,
                      identifier: "cmux.dialog.cloud.classic.killTerminal")
    }

    private static func closeQuestion(_ title: String, _ line: String, verb: String, identifier: String) -> CmuxDialogSpec {
        CmuxDialogSpec(title: title, lines: [line], buttons: [.cancel(CloudStrings.cancel), CmuxDialogButton(id: closeButton, title: verb, role: .destructive)], identifier: identifier)
    }

    /// A new terminal beside the others of `workspace`, else in the machine's first; a machine without one gets a workspace.
    private func newTerminal(_ session: ClassicCloudMachineSession, in workspace: String? = nil) async throws {
        let daemon = try await session.open()
        let targets = Self.workspaces(of: session).filter { workspace == nil || $0.id == workspace }
        let panes = targets.lazy.flatMap(\.screens).flatMap(\.panes), store = daemon.store, surface: SurfaceID
        if let pane = panes.first(where: { $0.tabs.contains { $0.kind == .pty } }) ?? panes.first, let connection = daemon.connection {
            surface = try await connection.newTab(in: pane.handle).surface
        } else if workspace != nil, let empty = targets.first {
            // The workspace the person chose holds nothing: its first terminal opens in it, not in another workspace.
            guard let key = empty.key, let first = try await host.fillWorkspace(key, session.machineID) else { throw Self.gone }
            surface = first
        } else {
            _ = try await open(session.machineID, create: true)
            return
        }
        // The tab shows once the machine's tree lists it.
        await ObservationDeadline(owner: "classic-cloud.new-terminal").until({ store.tab(surface: surface) != nil }, limit: .seconds(10))
        guard let tab = store.tab(surface: surface) else { return }
        inventory.lastOpened = session.machineID
        host.showTab(tab.id, session.machineID)
    }

    // MARK: Desktop and full client

    /// Classic desktop images ship Chrome and noVNC independently of the streaming browser host.
    public func openDesktopBrowser(_ session: ClassicCloudMachineSession) {
        // task-owner: one user request, bounded by the desktop and launch deadlines.
        Task {
            await reporting(session.machineID) { vms in
                let page = try await desktopPage(session)
                try await vms.openBrowser(session.machineID)
                show(page, in: .tab)
            }
        }
    }

    /// The page of display `number`. The first is the machine's own desktop, which Classic starts when asked.
    private func page(ofDisplay number: Int, _ session: ClassicCloudMachineSession) async throws -> URL {
        guard number > 1 else { return try await desktopPage(session) }
        _ = try await session.open()
        let local = try await session.inspection.forward(ClassicCloudMachineInspection.port(ofDisplay: number))
        return Self.desktop(page: URL(string: "/vnc.html?path=websockify", relativeTo: local), through: local)
    }

    /// The page of the machine's desktop. Classic starts the desktop and answers its page on the private network; this
    /// Mac reaches it through the machine's link.
    private func desktopPage(_ session: ClassicCloudMachineSession) async throws -> URL {
        guard let vms = inventory.vms else { throw Self.gone }
        _ = try await session.open()
        let port = ClassicCloudMachineInspection.desktopPort
        let page = try await vms.openPort(session.machineID, port), local = try await session.inspection.forward(port)
        return Self.desktop(page: page, through: local)
    }

    /// `page`'s path and query at `local`'s address. The page's own host and port, when its query names them, follow it.
    /// noVNC waits at its Connect button and keeps the machine's screen size unless asked, so it is asked as classic did.
    static func desktop(page: URL?, through local: URL) -> URL {
        guard let page, let from = URLComponents(url: page, resolvingAgainstBaseURL: false),
              var to = URLComponents(url: local, resolvingAgainstBaseURL: false) else { return local }
        (to.path, to.fragment) = (from.path, from.fragment)
        let asked = [("autoconnect", "1"), ("resize", "remote"), ("reconnect", "1"), ("reconnect_delay", "2000")]
        let named = (from.queryItems ?? []).filter { item in !asked.contains { $0.0 == item.name } }
        to.queryItems = named.map { item in
            switch item.name {
            case "host": URLQueryItem(name: item.name, value: to.host)
            case "port": URLQueryItem(name: item.name, value: to.port.map { String($0) })
            default: item
            }
        } + asked.map { URLQueryItem(name: $0.0, value: $0.1) }
        return to.url ?? local
    }

    /// The machine's whole cmux session in one terminal of this Mac.
    private func openFullClient(_ session: ClassicCloudMachineSession) async throws {
        _ = try await session.open()
        let socket = try await session.inspection.clientSocket()
        let command = [session.binary.path, "--socket", socket, "attach"].map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        try await host.runLocally?(command, session.name)
    }

    // MARK: Network and status

    private func editNetwork(_ session: ClassicCloudMachineSession) async throws {
        guard let vms = inventory.vms else { throw Self.gone }
        let state = try await vms.network(session.machineID)
        guard let window = host.window() else { return }
        let card = ClassicCloudNetworkCard(title: ClassicCloudStrings.networkFor(session.name), policy: state.policy, catalog: state.catalog, applied: state.applied, openPage: host.openURL)
        guard await card.ask(over: window), card.policy != state.policy || state.applied?.state == "failed" else { return }
        let saved = try await vms.network(session.machineID, replacing: card.policy)
        if saved.applied?.state == "failed" {
            session.daemon.logger.error("classic network rules not applied: \(saved.applied?.error ?? "no reason", privacy: .private)")
            CloudPresenter.show(session.name, ClassicCloudStrings.networkNotApplied, copyable: true, failed: true, in: host.window())
        } else {
            toast(session.name, ClassicCloudStrings.networkSaved)
        }
    }

    private func showStatus(_ session: ClassicCloudMachineSession) async throws {
        await session.inspection.readStats()
        guard let window = host.window() else { return }
        var lines = [ClassicCloudStrings.settled(session.state)].compactMap(\.self)
        lines += session.inspection.gauges(size: session.details.size).map { "\($0.title): \($0.value)" }
        if session.inspection.statsPhase == .failed { lines.append(ClassicCloudStrings.gaugesFailed) }
        if let address = session.details.privateAddress { lines.append(address) }
        let spec = CmuxDialogSpec(title: session.name, lines: lines, buttons: [CmuxDialogButton(id: "done", title: ClassicCloudStrings.done, role: .default)],
                                  leadsWithIcon: false, identifier: "cmux.dialog.cloud.classic.status")
        _ = await CmuxDialogCenter.shared.present(spec, in: .window(window))
    }

    /// CPU, memory and disk: what is used of what the machine has, or its size alone while nothing is measured.
    static func gauges(_ stats: ClassicCloudStats?, size: ClassicCloudMachineDetails.Shape?) -> [ClassicCloudDetailsView.Content.Gauge] {
        func used(_ used: Double?, of total: Double?) -> String? {
            guard let total else { return nil }
            let whole = (total / 1024).formatted(.number.precision(.fractionLength(0)))
            return used.map { ClassicCloudStrings.used(($0 / 1024).formatted(.number.precision(.fractionLength(1))), of: whole) } ?? ClassicCloudStrings.gigabytes(whole)
        }
        let cpus = stats?.cpus.map { Int($0) } ?? size?.vcpus
        let cpu = cpus.map { count in
            [stats?.cpuPercent.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) }, ClassicCloudStrings.vcpus(count)].compactMap(\.self).joined(separator: " · ")
        }
        return [(ClassicCloudStrings.cpu, cpu),
                (ClassicCloudStrings.memoryGauge, used(stats?.memoryUsedMb, of: stats?.memoryTotalMb ?? size?.memoryMb.map(Double.init))),
                (ClassicCloudStrings.disk, used(stats?.diskUsedMb, of: stats?.diskTotalMb ?? size?.diskMb.map(Double.init)))]
            .compactMap { title, value in value.map { .init(title: title, value: $0) } }
    }

    // MARK: Machines on their way

    func run(_ action: ClassicCloudCreateRow.Action, onCreate id: String) async {
        guard let create = inventory.creates.first(where: { $0.id == id }) else { return }
        switch action {
        case .cancel: inventory.cancel(create)
        case .dismiss: inventory.drop(create)
        case .refresh: inventory.reload()
        case .showError: await showError(create)
        case .copyError: copy(create.failure ?? "")
        case .retry: do { _ = try await inventory.finish(create, errorText: host.errorText) } catch {} // the row says why
        }
    }

    private func showError(_ create: ClassicCloudCreate) async {
        guard let window = host.window(), let failure = create.failure else { return }
        _ = await CmuxDialogCenter.shared.present(Self.createError(create.request.title, failure), in: .window(window))
    }

    static func createError(_ title: String, _ failure: String) -> CmuxDialogSpec {
        CmuxDialogSpec(title: ClassicCloudStrings.createFailed(title), lines: [ClassicCloudStrings.createFailedHelp, failure],
                       buttons: [CmuxDialogButton(id: "done", title: ClassicCloudStrings.done, role: .default)],
                       leadsWithIcon: false, identifier: "cmux.dialog.cloud.classic.createError")
    }

    /// Makes a machine in the background: its pending row shows it, and a failure stays there with Retry.
    private func make(_ request: ClassicCloudCreateRequest) async {
        do { _ = try await inventory.finish(inventory.begin(request), errorText: host.errorText) } catch {} // the row says why
    }
}
