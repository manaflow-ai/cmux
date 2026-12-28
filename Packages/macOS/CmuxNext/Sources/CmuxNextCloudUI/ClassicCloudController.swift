public import AppKit
public import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextDaemonService
import CmuxNextDesign
public import CmuxNextSettings
import Foundation

/// Where a page of a machine opens: the window's browser, a new tab, or a new pane beside.
public nonisolated enum ClassicCloudPlace: Sendable { case browser, tab, pane }

/// What a person does with their Classic Cloud machines: the Cloud v1 pane, the sidebar's machine headers and ⌘Y/⇧⌘Y all
/// run these, so each says and does the same. The App hands only what it alone has (``Host``), for one window.
@MainActor
public struct ClassicCloudController {
    public struct Host {
        /// Where dialogs and toasts show.
        public var window: () -> NSWindow?
        /// The machine whose workspace the window shows.
        public var currentMachine: () -> String?
        /// Shows workspace `id` in the window.
        public var show: (_ workspace: String) -> Void
        /// Makes a terminal workspace on a machine's daemon, in the window; its id.
        public var createWorkspace: (DaemonService) async throws -> String
        public var errorText: (any Error) -> String
        /// Whether NEXT Cloud's own release gate is open.
        public var nextCloudOpen: () -> Bool
        /// Shows a tab of a machine in its workspace.
        public var showTab: (_ tab: String, _ machine: String) -> Void
        /// Opens a page in the window's browser.
        public var openURL: (URL) -> Void
        /// Runs a command in a new terminal workspace of this Mac.
        public var runLocally: ((_ command: String, _ name: String) async throws -> Void)?
        /// A workspace's name as the sidebar shows it.
        public var workspaceName: (WorkspaceModel) -> String
        /// A tab's name as its strip shows it.
        public var tabName: (TabModel) -> String

        /// The active team, for the pane's header.
        public var team: () -> (name: String?, isSwitching: Bool) = { (nil, false) }
        /// The team menu, whose Invite and Create Team… run the pane's own dialogs.
        public var teamMenu: (_ invite: @escaping @MainActor @Sendable () -> Void, _ createTeam: @escaping @MainActor @Sendable () -> Void) -> NSMenu? = { _, _ in nil }
        /// Shows the team's members, and makes a team.
        public var manageTeam: () -> Void = {}
        public var createTeam: (_ name: String) -> Void = { _ in }
        /// Runs one of the app's actions on a machine's workspace or tab, as a person's press; `name` answers one that asks for it.
        public var perform: (ActionID, ActionTargetRef, _ name: String?, _ machine: String) -> Void = { _, _, _, _ in }
        /// An action's keys as the person set them.
        public var shortcut: (ActionID) -> String? = { _ in nil }
        /// The workspace the window shows.
        public var currentWorkspace: () -> String? = { nil }
        public var currentTab: () -> String? = { nil }
        /// The window's own browser tabs in a machine's pane, whose daemon keeps none.
        public var windowTabs: (PaneModel) -> [WindowTab] = { _ in [] }
        /// Makes the first terminal of a machine's workspace that holds none.
        public var fillWorkspace: (WorkspaceKey, _ machine: String) async throws -> SurfaceID? = { _, _ in nil }
        /// Opens a page in a new tab or a new pane of the window; nil: this window can not, and ``openURL`` does.
        public var openPage: ((URL, ClassicCloudPlace) -> Void)?

        public init(window: @escaping () -> NSWindow?, currentMachine: @escaping () -> String?, show: @escaping (String) -> Void,
                    createWorkspace: @escaping (DaemonService) async throws -> String, errorText: @escaping (any Error) -> String,
                    nextCloudOpen: @escaping () -> Bool, showTab: @escaping (String, String) -> Void = { _, _ in },
                    openURL: @escaping (URL) -> Void = { _ = LinkRouter.shared.open($0) }, runLocally: ((String, String) async throws -> Void)? = nil,
                    workspaceName: @escaping (WorkspaceModel) -> String = { $0.displayName }, tabName: @escaping (TabModel) -> String = { $0.displayTitle }) {
            (self.window, self.currentMachine, self.show) = (window, currentMachine, show)
            (self.createWorkspace, self.errorText, self.nextCloudOpen) = (createWorkspace, errorText, nextCloudOpen)
            self.tabName = tabName
            (self.showTab, self.openURL, self.runLocally, self.workspaceName) = (showTab, openURL, runLocally, workspaceName)
        }
    }

    /// A browser tab the window itself keeps in a machine's pane.
    public nonisolated struct WindowTab: Equatable, Sendable {
        let id, name: String
        public init(id: String, name: String) { (self.id, self.name) = (id, name) }
    }

    /// The pane's name: "Cloud v1".
    public static var title: String { ClassicCloudStrings.title }
    public let inventory: CloudClassicAppWiring
    let host: Host

    public init(inventory: CloudClassicAppWiring, host: Host) { (self.inventory, self.host) = (inventory, host) }

    // MARK: Open

    /// The workspaces of `session` a person opens: no Home, no chat-only ones (Classic VMs host no NEXT chats).
    static func workspaces(of session: ClassicCloudMachineSession) -> [WorkspaceModel] {
        session.daemon.store.workspaces.filter { !$0.isAnyHome && !$0.holdsOnlyAgentChats }
    }

    /// Wakes and connects machine `id`, then shows its first workspace, or a new one when it has none or `create`.
    @discardableResult
    public func open(_ id: String, create: Bool = false) async throws -> String {
        guard let session = inventory.sessions[key: id] else { throw Self.gone }
        let daemon = try await session.open()
        guard inventory.sessions[key: id] === session else { throw CancellationError() }
        inventory.lastOpened = id
        if !create, let workspace = Self.workspaces(of: session).first {
            host.show(workspace.id)
            return workspace.id
        }
        return try await host.createWorkspace(daemon)
    }

    /// ``open(_:create:)`` for a click: a failure is a toast named after the machine.
    public func openReporting(_ id: String, create: Bool = false) async {
        await reporting(id) { _ = try await open(id, create: create) }
    }

    /// Shows a listed workspace of a connected machine.
    func show(workspace: String, on id: String) {
        inventory.lastOpened = id
        host.show(workspace)
    }

    // MARK: Create

    /// The New Machine dialog, then the machine (the pane lists it on its way), then its first workspace. Nil when the
    /// person cancelled.
    public func newMachine(name: String = "", memoryMb: Int? = nil) async throws -> (machine: String, workspace: String)? {
        guard inventory.vms != nil, let account = inventory.account else { throw Self.gone }
        guard let request = await askNewMachine(name: name, memoryMb: memoryMb) else { return nil }
        // Classic makes and bills it in the active team: never in one the person switched to behind the dialog.
        guard inventory.account == account else { throw CloudV2MachineFlow.Refused(CloudStrings.createRetryOtherTeam) }
        toast(CloudV2MachineFlow.creating, "")
        let vm = try await inventory.finish(inventory.begin(request), errorText: host.errorText)
        return (vm.id, try await open(vm.id))
    }

    /// ``newMachine(name:memoryMb:)`` for a click.
    public func newMachineReporting() async {
        do { _ = try await newMachine() } catch { report(ClassicCloudStrings.newMachine, error) }
    }

    /// The New Machine dialog's id: only the person answers it, since Create spends.
    public nonisolated static let newMachineDialog = "cmux.classicCloud.new"
    /// Whether that dialog is up in any window.
    public static var isAskingForMachine: Bool {
        func holds(_ view: NSView) -> Bool { view is ClassicCloudMachineSheet || view.subviews.contains(where: holds) }
        return NSApp.windows.contains { $0 is OverlayHostPanel && $0.contentView.map(holds) == true }
    }
    private static let keepsAgentsUpdatedKey = "cloud.classic.keepsAgentsUpdated"

    private func askNewMachine(name: String, memoryMb: Int?) async -> ClassicCloudCreateRequest? {
        guard let window = host.window() else { return nil }
        let sources = { inventory.sessions.filter(\.details.canFork).map { ClassicCloudCreateRequest.Source(id: $0.machineID, name: $0.name) } }
        let keepsUpdated = UserDefaults.standard.object(forKey: Self.keepsAgentsUpdatedKey) as? Bool ?? true
        let initialSources = sources()
        let initialLimits = (inventory.limits ?? .init()).withMachineCount(inventory.sessions.count)
        let form = ClassicCloudMachineForm(name: name, memoryMb: memoryMb, keepsAgentsUpdated: keepsUpdated, limits: initialLimits, machines: initialSources)
        let sheet = ClassicCloudMachineSheet(form: form, actions: .init(
            load: {
                let vms = inventory.vms
                async let catalog = try? await vms?.networkCatalog()
                await inventory.reload()?.value
                let machines = sources()
                return ((inventory.limits ?? .init()).withMachineCount(inventory.sessions.count), machines, await catalog)
            },
            editNetwork: { policy, catalog in
                let card = ClassicCloudNetworkCard(title: ClassicCloudStrings.network, policy: policy, catalog: catalog, openPage: host.openURL)
                return await card.ask(over: window) ? card.policy : nil
            },
            openPage: { host.openURL($0) }, upgrade: { openPlans() }))
        guard await sheet.ask(over: window) else { return nil }
        if !sheet.form.isFork { UserDefaults.standard.set(sheet.form.keepsAgentsUpdated, forKey: Self.keepsAgentsUpdatedKey) }
        return sheet.form.request
    }

    // MARK: Team

    func invite() async {
        guard let window = host.window(), let vms = inventory.vms, let team = inventory.activeTeam else { return }
        let card = ClassicCloudInviteCard(team: team.name, actions: .init(
            seats: { await inventory.teamSeats() }, send: { try await vms.invite($0, team: team.id, asAdmin: $1) }, link: { try await vms.inviteLink(team: team.id) },
            copy: { copy($0) }, errorText: { host.errorText($0) }, manage: { host.manageTeam() },
            missed: { CloudPresenter.show(ClassicCloudStrings.inviteTo(team.name), $0, copyable: true, failed: true, in: host.window()) }))
        _ = await card.ask(over: window)
    }

    static var teamQuestion: CmuxDialogSpec {
        CmuxDialogSpec(title: ClassicCloudStrings.createTeam, lines: [ClassicCloudStrings.createTeamHelp],
                       fields: [.text("name", initial: "", label: ClassicCloudStrings.teamName)],
                       buttons: [.cancel(CloudStrings.cancel), CmuxDialogButton(id: "create", title: CloudStrings.createConfirmButton, role: .default)],
                       leadsWithIcon: false, identifier: "cmux.dialog.cloud.classic.createTeam")
    }

    func createTeam() async {
        guard let window = host.window() else { return }
        let answer = await CmuxDialogCenter.shared.present(Self.teamQuestion, in: .window(window))
        let name = answer.values["name"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if answer.button == "create", !name.isEmpty { host.createTeam(name) }
    }

    func openPlans() { Self.plans.map(host.openURL) }

    private static let plans = URL(string: "https://cmux.com/pricing")

    // MARK: Pause, rename, delete

    func pause(_ session: ClassicCloudMachineSession) async {
        await reporting(session.machineID) {
            guard let vms = inventory.vms else { throw Self.gone }
            try await vms.pause(session.machineID)
            session.disconnect(stage: "paused")
        }
    }

    func rename(_ session: ClassicCloudMachineSession) async {
        guard let window = host.window() else { return }
        let spec = CmuxDialogSpec(title: ClassicCloudStrings.renameTitle(session.name), lines: [ClassicCloudStrings.renameHelp],
                                  fields: [.text("name", initial: session.name, label: ClassicCloudStrings.label)],
                                  buttons: [.cancel(CloudStrings.cancel), CmuxDialogButton(id: "rename", title: ClassicCloudStrings.rename, role: .default)],
                                  leadsWithIcon: false, identifier: "cmux.dialog.cloud.classic.rename")
        let answer = await CmuxDialogCenter.shared.present(spec, in: .window(window))
        let name = answer.values["name"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard answer.button == "rename", name != session.name else { return }
        await reporting(session.machineID) {
            guard let vms = inventory.vms else { throw Self.gone }
            try await vms.rename(session.machineID, to: name)
            // Without a label the machine goes by its own name, which the list knows.
            if name.isEmpty { await inventory.reload()?.value } else { session.name = name }
        }
    }

    func delete(_ session: ClassicCloudMachineSession) async {
        guard let window = host.window() else { return }
        let spec = CmuxDialogSpec(title: ClassicCloudStrings.deleteTitle(session.name), lines: [ClassicCloudStrings.deleteBody],
                                  buttons: [.cancel(CloudStrings.cancel), CmuxDialogButton(id: "delete", title: ClassicCloudStrings.delete, role: .destructive)],
                                  identifier: "cmux.dialog.cloud.classic.delete")
        let answer = await CmuxDialogCenter.shared.present(spec, in: .window(window))
        guard answer.button == "delete" else { return }
        await reporting(session.machineID) {
            guard let vms = inventory.vms else { throw Self.gone }
            try await vms.delete(session.machineID)
            await inventory.reload()?.value
        }
    }

    // MARK: ⌘Y and ⇧⌘Y

    /// Which machine New Cloud Workspace opens on, as Classic chose: the one the window shows, the last opened, a running
    /// one, then any that has not failed. Nil: none, and the New Machine dialog follows.
    static func resolve(current: String?, last: String?, machines: [(id: String, state: ClassicCloudMachineSession.State)]) -> String? {
        let usable = machines.filter { $0.state != .failed }
        for id in [current, last].compactMap({ $0 }) where usable.contains(where: { $0.id == id }) { return id }
        return (usable.first { $0.state == .connected || $0.state == .ready } ?? usable.first)?.id
    }

    /// What New Cloud Workspace (⌘Y) or New Cloud Machine (⇧⌘Y) does for a paid Classic account. Nil hands the run to NEXT
    /// Cloud: the account has no paid Classic plan, or the run names a NEXT machine or provider while NEXT Cloud is open.
    public func effect(_ action: ActionID, _ invocation: ActionInvocation) -> ActionEffect? {
        guard inventory.isClassicEntitled else { return nil }
        let target = invocation.target.flatMap { $0.kind == .machine ? $0.id : nil }
        let provider = invocation["provider"]?.stringValue?.lowercased()
        let namesNext = provider.map { !["", "classic", "v1"].contains($0) } ?? false
        if namesNext || target.map({ inventory.sessions[key: $0] == nil }) ?? false {
            return host.nextCloudOpen() ? nil : .refused(ClassicCloudController.gone.message)
        }
        return .applied(result: {
            do {
                if action == "newCloudWorkspace", let id = target ?? pick() {
                    return .success(["machine_id": .string(id), "workspace_id": .string(try await open(id, create: true))])
                }
                let size = invocation["size"]?.stringValue.flatMap(Int.init)
                guard let made = try await newMachine(name: invocation["name"]?.stringValue ?? "", memoryMb: size) else {
                    return .success(["cancelled": .bool(true)])
                }
                return .success(["machine_id": .string(made.machine), "workspace_id": .string(made.workspace)])
            } catch is CancellationError {
                return .success(["cancelled": .bool(true)])
            } catch {
                return .failure(ActionWorkFailure(refusal: .unavailable, reason: host.errorText(error)))
            }
        })
    }

    private func pick() -> String? {
        Self.resolve(current: host.currentMachine(), last: inventory.lastOpened, machines: inventory.sessions.map { ($0.machineID, $0.state) })
    }

    // MARK: Results

    /// `value`, or the refusal a person reads when the app part it came from is gone.
    public static func live<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw gone }
        return value
    }

    static var gone: AgentPaneCloudMachines.ClassicRefusal { .init(code: "cloud.classic.gone", message: ClassicCloudStrings.gone) }

    func reporting(_ id: String, _ work: () async throws -> Void) async {
        let name = inventory.sessions[key: id]?.name ?? ClassicCloudStrings.title
        do { try await work() } catch { report(name, error) }
    }

    private func report(_ title: String, _ error: any Error) {
        guard !(error is CancellationError) else { return }
        CloudPresenter.show(title, host.errorText(error), copyable: true, failed: true, in: host.window())
    }

    func toast(_ title: String, _ body: String) { CloudPresenter.show(title, body, in: host.window()) }
}

extension CloudClassicAppWiring {
    /// The actions that run on Classic machines: a paid Classic account keeps them while NEXT Cloud's gate is closed.
    public static let actionIDs: Set<ActionID> = ["newCloudWorkspace", "newCloudMachine"]

    public func keeps(_ action: ActionID) -> Bool { isClassicEntitled && Self.actionIDs.contains(action) }
}

extension ClassicCloudController {
    /// The press ``Host/perform`` makes. The pane asked before a close; every other action asks for itself.
    public static func invocation(of action: ActionID, on target: ActionTargetRef, name: String?, machine: String) -> ActionInvocation {
        let press = ActionInvocation(target: target, arguments: name.map { ["name": .string($0)] } ?? [:]).onMachine(machine)
        return action == "closeWorkspace" || action == "closeTab" ? press.confirmed() : press
    }
}
