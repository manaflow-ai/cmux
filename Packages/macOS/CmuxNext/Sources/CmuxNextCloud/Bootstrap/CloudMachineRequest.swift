import CmuxNextCompat
public import CmuxNextWakeups
import Darwin
public import Foundation

/// The settings a create no person started reads: whether it asks first
/// (`cloud.agentsStartWithoutAsking` off) and whether the new machine idle-pauses
/// (`labs.pauseAgentMachines`, the Mac pause/resume experiment).
public struct CloudMachineCreatePolicy: Sendable {
    public var asksFirst: Bool
    public var pauseAgentMachines: Bool

    public init(asksFirst: Bool = false, pauseAgentMachines: Bool = false) {
        self.asksFirst = asksFirst
        self.pauseAgentMachines = pauseAgentMachines
    }
}

/// What `cloud new-machine` asked for beyond the plan's default machine, in one call:
/// `cmux cloud new-machine --persistent --size medium --name a fleet host --bootstrap lane
/// --bootstrap-script tools/lane-vm-bootstrap` (leo-workspace machines/lane-vms.md). A bare
/// New Cloud Machine (palette, menu, a plain CLI run) is ``isDefault`` and takes the old path.
public struct CloudMachineRequest: Equatable, Sendable {
    /// The first supported idle-pause interval for the Mac pause/resume experiment.
    /// The server accepts only the values in ``CloudMachine/idlePauseChoices``.
    public static let experimentIdlePauseMinutes = 15
    public var name: String?
    /// The size's name (`medium`) and its memory, which the create sends (`memoryMb`); the
    /// server's size ladder picks the vCPUs from it.
    public var size: String?
    public var memoryMb: Int?
    /// The vCPUs the size names (`6` for `--size 6x12`, `4` for `medium`), sent with ``memoryMb`` so the server
    /// makes that exact shape (cmux-platform#2729). Nil: the default machine's.
    public var cpu: Int?
    /// The machine's idle auto-pause is Off from its create (`idlePauseMinutes` 0).
    public var persistent = false
    /// `--bootstrap-script FILE` (absolute: the CLI resolved it against its working directory).
    public var bootstrapPath: String?
    public var bootstrapKind: CloudMachineBootstrap.Kind = .plain
    /// `--machine-config FILE` (``CloudMachineConfig``), absolute like ``bootstrapPath``.
    public var machineConfigPath: String?
    /// `--repo OWNER/NAME[@REF]`, cloned before the script (or alone).
    public var repo: CloudMachineRepo?
    /// The chat's pick (``CloudWorkPick/autosize``): the server sizes the machine for the task
    /// unless ``memoryMb`` names a size. Not a request option of its own (``isDefault``): a bare
    /// create from a chat still takes the plain path, sized for that chat.
    public var autosize: CloudAutosizeRequest?
    /// One key per request: the creation's Retry sends it again, so a create that reached the
    /// server but whose answer was lost does not make a second machine.
    /// A new key has no route yet (``route``).
    public var idempotencyKey = UUID().uuidString { didSet { if idempotencyKey != oldValue { route = nil } } }
    /// The create was sent at least once with ``idempotencyKey``.
    public var wasSent = false
    /// The route the first send with ``idempotencyKey`` took (``createRoute(personsOwnCreate:team:)``): every
    /// Retry of the key takes it, as the server keeps each key per caller. Nil until that send.
    public var route: CloudCreateRoute?
    /// The team the first send went to (`X-Cmux-Team-Id`): the key is scoped per team, so every
    /// retry, and the bootstrap and idle-pause calls on the machine, go to this team.
    public var team: String?
    /// The approval request this create's key was answered with: a Retry while the approved create
    /// still runs waits for it instead of answering a request that is already closed.
    public var approvedRequest: String?
    /// The approval request an attempt with this key began answering (set before the answer goes out):
    /// a Retry after that attempt was cancelled mid-answer may find the request running, its feed item
    /// closed, and waits for it like an answered one.
    public var answeringRequest: String?
    /// The same create as a new one: a new key, with no team, route or approval (Rust `create_flow::change_key`'s `renew`), for a
    /// create the server refused outright whose contract asks again with a new key (``CloudStartCore/createMachineGoneRetries(_:attempt:)``).
    public var renewed: CloudMachineRequest {
        var next = self; next.idempotencyKey = UUID().uuidString
        (next.wasSent, next.team, next.approvedRequest, next.answeringRequest) = (false, nil, nil, nil); return next
    }
    /// The loaded bootstrap (``loadScript(work:)``), started by the create itself once the machine
    /// exists, so the creation's Retry starts it too.
    public var script: CloudMachineBootstrap?
    /// The loaded `--machine-config` (``loadMachineConfig(work:)``), applied by the create after the bootstrap starts.
    public var machineConfig: CloudMachineConfig?
    /// A Cloud environment (`env_…`) to boot the machine in (`cloud.environment.boot`, cmux-next
    /// Cloud only): from its snapshot when it is built, otherwise from the image with its setup started
    /// on the machine. Not an option of the machine itself, so ``isDefault`` ignores it.
    public var environment: String?
    /// The ladder size a chat's folder needs (``CloudChatSize``, from the start's preflight): the create asks at least
    /// its vCPUs, memory and disk (``atLeast(cpu:memoryMb:diskMb:)``). Nil: the create's own default.
    public var chatSize: CloudChatSize?
    /// The disk in MiB a chat's folder needs past ``chatSize``'s own (``CloudChatSize/grownDiskMb(_:bytes:planMax:)``):
    /// the create asks at least it. Nil: the size's own.
    public var chatDiskMb: Int?
    /// The largest size the plan gives, as the chat's start knew it (``CloudChatSize/planned(bytes:planMax:)``'s
    /// `planMax`); nil: not known.
    public var chatPlanMax: CloudChatSize?
    /// The bytes of the chat's folder, as its start counted them; nil: not counted.
    public var chatFolderBytes: Int64?
    /// The size a projected folder's footprint wants (the start's ``CloudChatSize`` from its preflight's `footprint_size`),
    /// already within the plan: the create asks at least its vCPUs, memory and disk whatever ``chatPlanMax`` says. Nil: none.
    public var chatFootprint: CloudChatSize?
    /// The size the person picked for this chat (the composer's Cloud options, ``CloudChatSize``): the machine is that
    /// size's whole row, whatever the create's default machine (`cloud.defaultMachineSize`) or the plan as known (a pick
    /// past the plan is refused before any create). `sm` keeps the warm spare's 20 GB disk so it still claims one.
    /// Nil: no pick, the default machine and ``chatSize`` decide.
    public var chatPick: CloudChatSize?
    /// The warm spare's disk in MiB (the `sm` row of `cloud.defaultMachineSize`): a create of `sm` asks it to claim a spare.
    static let spareDiskMb = 20_480

    /// The create's `size` axes for a chat's folder, never below the default machine's `cpu`, `memoryMb` and `diskMb`.
    /// The disk is at least ``chatSize``'s and ``chatDiskMb``. ``chatSize`` is picked for its disk, so its vCPUs and
    /// memory are raised only as far as the plan's largest size has (``chatPlanMax``; not known: not raised): a folder
    /// that needs a large disk never asks more vCPUs than the plan gives, which the server refuses. One case keeps the
    /// size's whole row: a folder the disk asked does not hold, whose create the server is to refuse with its upgrade.
    public func atLeast(cpu: Int, memoryMb: Int, diskMb: Int) -> (cpu: Int, memoryMb: Int, diskMb: Int) {
        // A pick is the machine: its row replaces the default it would only raise (a setting of `lg` under a pick of `sm`),
        // and its vCPUs and memory stand when the plan is not known.
        let base = chatPick.map { ($0.cpu, $0.memoryMb, $0 == .sm ? Self.spareDiskMb : $0.diskMb) } ?? (cpu, memoryMb, diskMb)
        let sized = atLeastForFolder(cpu: base.0, memoryMb: base.1, diskMb: base.2)
        guard let chatFootprint else { return sized }
        return (max(sized.cpu, chatFootprint.cpu), max(sized.memoryMb, chatFootprint.memoryMb), max(sized.diskMb, chatFootprint.diskMb))
    }

    /// ``atLeast(cpu:memoryMb:diskMb:)`` for the folder's disk alone (``chatSize``), before its footprint.
    private func atLeastForFolder(cpu: Int, memoryMb: Int, diskMb: Int) -> (cpu: Int, memoryMb: Int, diskMb: Int) {
        guard let chatSize else { return (cpu, memoryMb, diskMb) }
        let disk = max(diskMb, chatSize.diskMb, chatDiskMb ?? 0)
        let floor = chatFolderBytes.map { CloudChatSize.floorDiskBytes($0) ?? .max } ?? 0
        guard floor <= Int64(disk) * 1_048_576 else { return (max(cpu, chatSize.cpu), max(memoryMb, chatSize.memoryMb), disk) }
        return (max(cpu, min(chatSize.cpu, chatPlanMax?.cpu ?? cpu)), max(memoryMb, min(chatSize.memoryMb, chatPlanMax?.memoryMb ?? memoryMb)), disk)
    }

    public init(name: String? = nil, size: String? = nil, memoryMb: Int? = nil, cpu: Int? = nil, persistent: Bool = false,
                bootstrapPath: String? = nil, bootstrapKind: CloudMachineBootstrap.Kind = .plain, repo: CloudMachineRepo? = nil) {
        self.name = name
        self.size = size
        self.memoryMb = memoryMb
        self.cpu = cpu
        self.persistent = persistent
        self.bootstrapPath = bootstrapPath
        self.bootstrapKind = bootstrapKind
        self.repo = repo
    }

    public var isDefault: Bool { name == nil && size == nil && !persistent && bootstrapPath == nil && machineConfigPath == nil && repo == nil }

    /// The idle pause a new machine is given, nil to leave the server's. A persistent machine is
    /// never idle-paused (0). The Mac pause/resume experiment (`labs.pauseAgentMachines`, opt-in)
    /// gives a nonpersistent machine an agent started the 15-minute pause; a person's create keeps
    /// the server's default.
    public func idlePauseMinutes(startedByPerson: Bool, pauseAgentMachines: Bool) -> Int? {
        if persistent { return 0 }
        return pauseAgentMachines && !startedByPerson ? Self.experimentIdlePauseMinutes : nil
    }

    /// The create takes the plain path (the New Cloud Workspace dialog, or the bare create). One with an
    /// ``environment`` never does: that path would make the machine without it.
    public var takesPlainPath: Bool { isDefault && environment == nil }

    /// Where a named create in a Cloud environment (`cloud new-machine --name N --environment E`, which
    /// `cloud start-chat --environment` runs) stands against the machines this app knows.
    public enum NamedCreate: Equatable, Sendable {
        /// No machine and no create on its way has the name: make it.
        case free
        /// The machine list is not one the server answered just now for this account: it says nothing.
        case unread
        /// A machine has the name, or a create of it is on its way (or failed, waiting for Retry).
        case taken
    }

    /// ``NamedCreate`` for `name`: `listCurrent` is whether the list is current, `machines` its titles and
    /// `creating` the names of the creates on their way.
    public static func namedCreate(_ name: String, listCurrent: Bool, machines: [String], creating: [String]) -> NamedCreate {
        guard listCurrent else { return .unread }
        return machines.contains(name) || creating.contains(name) ? .taken : .free
    }

    /// ``NamedCreate`` of this request when it is named and boots in an ``environment`` (else ``free``): the
    /// list is read again (`refresh`) when it is not current, then judged with no wait between the judging and
    /// the caller's create, so a second ask for the name sees this one's create. `creating(name)` is the
    /// names of the creates on their way, with `name` when a `cloud start-session --name` is making it.
    public func namedCreate(listCurrent: () -> Bool, refresh: () async -> Void, machines: () -> [String],
                            creating: (String) -> [String]) async -> NamedCreate {
        guard environment != nil, let name else { return .free }
        if !listCurrent() { await refresh() }
        return Self.namedCreate(name, listCurrent: listCurrent(), machines: machines(), creating: creating(name))
    }

    /// A file this request names (``bootstrapPath``, ``machineConfigPath``) could not be read, is
    /// empty or is over its size limit.
    public struct ScriptUnreadable: Error, Equatable {
        public var path: String
    }

    /// The bootstrap script from ``bootstrapPath``, read on `work`'s files lane, with ``repo``; a
    /// repo alone runs ``CloudMachineBootstrap/noScript``; nil with neither.
    public func loadScript(work: BackgroundWork) async throws -> CloudMachineBootstrap? {
        guard let path = bootstrapPath else { return repo.map { CloudMachineBootstrap(kind: .plain, contents: CloudMachineBootstrap.noScript, repo: $0) } }
        return CloudMachineBootstrap(kind: bootstrapKind, contents: try await Self.load(path, max: CloudMachineBootstrap.maxBytes, work: work), repo: repo)
    }

    /// The machine config from ``machineConfigPath``, read on `work`'s files lane; nil without one.
    public func loadMachineConfig(work: BackgroundWork) async throws -> CloudMachineConfig? {
        guard let path = machineConfigPath else { return nil }
        return CloudMachineConfig(contents: try await Self.load(path, max: CloudMachineConfig.maxBytes, work: work))
    }

    /// A regular file of at most `max` bytes, not empty; ``ScriptUnreadable`` otherwise. One open
    /// descriptor is checked (fstat: a regular file, never a FIFO or a device) and read with a hard
    /// limit, so a file swapped or grown after the check is never read past `max`.
    public static func load(_ path: String, max: Int, work: BackgroundWork) async throws -> Data {
        let data = try? await work.run(.userBlocking, mayBlock: .files) { () -> Data? in
            let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= off_t(max) else { return nil }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while data.count <= max {
                let read = buffer.withUnsafeMutableBytes { blockingRead(fd, $0.baseAddress, $0.count) }
                guard read > 0 else { return read == 0 ? data : nil }
                data.append(contentsOf: buffer[..<read])
            }
            return nil  // grew past `max` while it was read
        } ?? nil
        guard let data, !data.isEmpty, data.count <= max else { throw ScriptUnreadable(path: path) }
        return data
    }
}
