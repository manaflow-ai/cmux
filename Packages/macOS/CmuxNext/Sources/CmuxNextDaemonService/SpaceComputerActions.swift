public import CmuxNextActions
public import CmuxNextDaemon
import Foundation

/// Set Space Computer… and Set Space Folder… (remote-spaces scenarios S8, S28): a space's computer after it
/// was made, and the folder its new workspaces start in on that computer. A change of computer moves nothing:
/// the workspaces the space shows stay where they run and stay in the space (``RemoteSpaceCoordinator`` keeps
/// `follows`). A folder names a place on one computer, so a change of computer clears it.
@MainActor
public final class SpaceComputerActions {
    /// The App's parts: the targeted space, the known hosts and the folder picker.
    public struct Host {
        public var room: @MainActor (ActionInvocation) throws -> ProfileModel
        /// This Mac's daemon, which holds every space.
        public var home: @MainActor () -> DaemonService
        /// Known hosts (connected machines, `~/.ssh/config` aliases) as values of `computer`.
        public var hosts: @MainActor () -> [ActionEnumCase]
        /// The SSH destination of an App machine id, to check the space's own computer.
        public var destination: @MainActor (String) -> String?
        /// Opens the cmux picker over `daemon`'s folders at `start`, titled with the computer's name (nil: this
        /// Mac); false when it cannot (no window, or the computer does not share its folders).
        public var pickFolder: @MainActor (_ daemon: DaemonService, _ start: String?, _ title: String?,
                                           _ chosen: @escaping @MainActor (String) -> Void) -> Bool

        public init(room: @escaping @MainActor (ActionInvocation) throws -> ProfileModel,
                    home: @escaping @MainActor () -> DaemonService,
                    hosts: @escaping @MainActor () -> [ActionEnumCase],
                    destination: @escaping @MainActor (String) -> String?,
                    pickFolder: @escaping @MainActor (DaemonService, String?, String?, @escaping @MainActor (String) -> Void) -> Bool) {
            self.room = room
            self.home = home
            self.hosts = hosts
            self.destination = destination
            self.pickFolder = pickFolder
        }
    }

    /// The suggestion source of `computer` (the catalog's `spaceComputers`).
    public static let computerSource = "spaceComputers"
    /// The `computer` value of This Mac.
    public static let thisMac = "local"

    private let registry: ActionRegistry
    private let coordinator: RemoteSpaceCoordinator
    private let defaults: RoomDefaultsUpdates
    private let host: Host

    public init(registry: ActionRegistry, coordinator: RemoteSpaceCoordinator, defaults: RoomDefaultsUpdates, host: Host) {
        self.registry = registry
        self.coordinator = coordinator
        self.defaults = defaults
        self.host = host
    }

    /// The Computer ▸ submenu and the palette's step list This Mac and the known hosts, the space's own checked.
    /// Call after both actions are bound; a pinned catalog without them leaves every list as it was.
    public func installChoices() {
        let otherSuggestions = registry.argumentSuggestions, otherMenu = registry.menuChoices
        registry.argumentSuggestions = { [weak self] source in
            guard source == Self.computerSource, let self else { return otherSuggestions?(source) ?? [] }
            return self.host.hosts()
        }
        registry.menuChoices = { [weak self] source in
            guard source == Self.computerSource, let self else { return otherMenu?(source) }
            let pinned = self.registry.descriptor(for: "space.setComputer")?.arguments.first?.suggestions?.pinned ?? []
            return pinned + self.host.hosts()
        }
        ActionTargetTitles.setChoiceState("space.setComputer", in: registry) { [weak self] target in
            guard let self, let room = try? self.host.room(ActionInvocation(target: target)) else { return nil }
            return self.computer(of: room.id)
        }
    }

    /// `local`, the destination of the space's remote computer, or nil when no link of this app names it.
    public func computer(of space: ProfileID) -> String? {
        guard coordinator.resolution(for: space).isRemote else { return Self.thisMac }
        return coordinator.machineID(for: space).flatMap(host.destination)
    }

    /// Set Space Computer…: `computer` is `local` or an SSH destination. The same computer is no change.
    public func setComputer(_ invocation: ActionInvocation) throws {
        let room = try host.room(invocation)
        guard let value = invocation["computer"]?.stringValue?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
            guard invocation.origin == .user, registry.ask("space.setComputer", invocation, ActionArgumentAsk(argument: "computer")) else {
                throw ActionFailure.invalidTarget(RefusalStrings.spaceComputerRequired)
            }
            return
        }
        let toThisMac = value.caseInsensitiveCompare(Self.thisMac) == .orderedSame
        guard (toThisMac ? Self.thisMac : value) != computer(of: room.id) else { return }
        if toThisMac {
            coordinator.unbindToLocal(space: room.id)
        } else {
            try coordinator.bind(space: room.id, destination: value, offerInstall: invocation.isPersonsRequest, showsWhenReady: false)
        }
        if room.defaults?.cwd?.isEmpty == false { save(cwd: nil, to: room.id) }
    }

    /// Set Space Folder…: `folder` (empty clears it), else the picker over the space's computer, else its name asked
    /// as text (a computer that is offline or does not share its folders).
    public func setFolder(_ invocation: ActionInvocation) throws {
        let room = try host.room(invocation)
        let resolution = coordinator.resolution(for: room.id)
        if invocation["folder"] != nil {
            let patch = try RoomDefaultsArguments.folder(invocation, onThisMac: !resolution.isRemote)
            return defaults.apply(to: room.id, on: host.home()) { patch.applied(to: $0) }
        }
        guard invocation.origin == .user else { throw ActionFailure.invalidTarget(RefusalStrings.spaceFolderRequired) }
        let current = room.defaults?.cwd.flatMap { $0.isEmpty ? nil : $0 }, id = room.id
        if let daemon = resolution.daemon, let start = resolution.isRemote ? Self.remoteStart(current, on: daemon) : .some(current),
           host.pickFolder(daemon, start, coordinator.computerLabel(for: id), { [weak self] in self?.save(cwd: $0, to: id) }) {
            return
        }
        guard registry.ask("space.setFolder", invocation, ActionArgumentAsk(argument: "folder", initialText: current)) else {
            throw ActionFailure.invalidTarget(RefusalStrings.spaceFolderRequired)
        }
    }

    /// One page of the folders at `path` on `daemon` (`fs.list`), for the picker over that computer.
    public static func folders(in path: String, limit: Int, on daemon: DaemonService?) async -> RemoteFolderPage {
        guard let connection = daemon?.connection else { return RemoteFolderPage(failure: .other) }
        do {
            let page = try await connection.request(FileSystemListRequest(foldersIn: path, limit: limit))
            return RemoteFolderPage(folders: page.entries.filter(\.isFolder).map(\.name), remaining: max(0, page.total - page.entries.count))
        } catch {
            switch RemoteFilePageFiles.code(of: error) {
            case "fs.not_found"?: return RemoteFolderPage(failure: .notFound)
            case "fs.permission_denied"?: return RemoteFolderPage(failure: .permissionDenied)
            case "fs.not_a_directory"?: return RemoteFolderPage(failure: .notAFolder)
            default: return RemoteFolderPage(failure: .other)
            }
        }
    }

    // MARK: Private

    private func save(cwd: String?, to space: ProfileID) {
        defaults.apply(to: space, on: host.home()) { RoomDefaultsArguments.Patch(cwd: .some(cwd), env: nil).applied(to: $0) }
    }

    /// Where the picker over a remote computer opens: the space's folder, else a folder a terminal there is in.
    /// Nil when neither is known: the app does not know that computer's home.
    private static func remoteStart(_ current: String?, on daemon: DaemonService) -> String?? {
        if let current, current.hasPrefix("/") { return .some(current) }
        let tabs = daemon.store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
        return tabs.compactMap(\.cwd).first { $0.hasPrefix("/") }.map { .some($0) }
    }
}

/// One page of a remote computer's folders (``SpaceComputerActions/folders(in:limit:on:)``).
public nonisolated struct RemoteFolderPage: Sendable, Equatable {
    public nonisolated enum Failure: Sendable, Equatable { case notFound, permissionDenied, notAFolder, other }

    public var folders: [String] = []
    /// Folders past this page.
    public var remaining = 0
    public var failure: Failure?
}

extension ProfileModel {
    /// The space's terminal defaults for a workspace made on `daemon`: only when `daemon` is the space's computer
    /// (This Mac's `home` for a space bound to none), so a folder of one computer never reaches another.
    public func defaults(on daemon: DaemonService, home: DaemonService) -> ProfileDefaults? {
        let session = defaultSessionID.flatMap { $0.isEmpty || $0 == home.store.registryID ? nil : $0 }
        guard let session else { return daemon.isLocal ? defaults : nil }
        return daemon.store.registryID == session ? defaults : nil
    }
}

extension RemoteSpaceCoordinator {
    /// The App machine id of `space`'s remote computer; nil for This Mac, or a binding no machine of this app names.
    public func machineID(for space: ProfileID) -> String? {
        switch resolution(for: space) {
        case .local: nil
        case .remote(let daemon): daemon.machineID
        case .connecting(_, let machineID): machineID
        }
    }

    /// Whether `space`'s computer needs the person (the Space dot): its machine link's own state (`link`, by App
    /// machine id) while the space waits for it; a binding to a machine this app holds no link to counts too.
    public func needsAttention(_ space: ProfileID, link: (String) -> Bool?) -> Bool {
        guard case .connecting(_, let machineID) = resolution(for: space) else { return false }
        return machineID.flatMap(link) ?? true
    }
}
