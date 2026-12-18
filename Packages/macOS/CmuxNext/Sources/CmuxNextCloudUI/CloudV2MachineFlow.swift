public import CmuxNextActions
public import Foundation

/// New Cloud Machine (`newCloudMachine`, Shift-Cmd-Y) and New Cloud Workspace (`newCloudWorkspace`, Cmd-Y) on Cloud v2,
/// as classic cmux ran them: New Cloud Machine always makes a machine of the active team; New Cloud Workspace opens on
/// the machine named (`--target machine:<id>`), else the last usable one, else makes one as New Cloud Machine does.
/// The App binds both and shows what happens (``creating``, ``createdTitle``); the decisions are here.
public nonisolated struct CloudV2MachineFlow: Sendable {
    /// What a New Cloud Machine run asks for.
    public nonisolated struct Request: Sendable, Equatable {
        /// The control plane's size (`sm`..`2xl`).
        public var size: String
        /// The name asked for, else the control plane's next `machine-N`.
        public var name: String?
        public init(size: String, name: String? = nil) { (self.size, self.name) = (size, name) }
    }

    /// A run refused before anything is sent, in the person's words.
    public nonisolated struct Refused: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
        public var reason: String
        public var notFound = false
        public init(_ reason: String, notFound: Bool = false) { (self.reason, self.notFound) = (reason, notFound) }
        public var description: String { reason }
        public var errorDescription: String? { reason }
    }

    /// Arguments of New Cloud Machine that Cloud v2 does not take (the catalog's, from the retired Cloud): a run that
    /// names one is refused, never run without it.
    public static let unsupportedArguments = ["persistent", "bootstrap", "bootstrapScript", "machineConfig", "repo", "environment"]

    public let api: CloudV2MachineAPI
    public init(api: CloudV2MachineAPI) { self.api = api }

    /// The request `invocation` makes. `defaultSize`: Settings > Cloud > Default Machine Size (`auto` and anything
    /// unknown is `sm`). Throws ``Refused`` for a provider this build cannot create on, an unknown size or an argument
    /// Cloud v2 does not take.
    public static func request(_ invocation: ActionInvocation, defaultSize: String?) throws -> Request {
        let provider = invocation["provider"]?.stringValue
        guard Self.isCloudV2(provider) else { throw Refused(Self.unknownProvider(provider ?? "")) }
        for name in unsupportedArguments {
            switch invocation[name] {
            case nil, .bool(false)?: continue
            case .string(let text)? where text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: continue
            default: throw Refused(Self.unsupportedOption(name))
            }
        }
        let size: String
        if let asked = invocation["size"]?.stringValue, !asked.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let known = CloudV2MachineAPI.size(argument: asked) else { throw Refused(Self.unknownSize(asked)) }
            size = known
        } else {
            size = defaultSize.flatMap(CloudV2MachineAPI.size(argument:)) ?? "sm"
        }
        let name = invocation["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Request(size: size, name: name?.isEmpty == false ? name : nil)
    }

    /// Makes the machine.
    public func create(_ request: Request) async throws -> CloudV2Machine {
        try await api.create(size: request.size, name: request.name)
    }

    /// New Cloud Workspace's machine before any is made: `target` (a machine id) when named, else the last usable one;
    /// nil when there is none, and New Cloud Machine's create follows. A named machine that is not one of the person's
    /// usable Cloud v2 machines is refused (`notFound`).
    public func existing(target: String?) async throws -> CloudV2Machine? {
        let machines = try await api.list()
        guard let target else { return CloudV2MachineAPI.lastUsable(machines) }
        guard let machine = machines.first(where: { $0.id == target }), machine.isUsable else {
            throw Refused(Self.noSuchMachine(target), notFound: true)
        }
        return machine
    }

    /// The fields `action.run` answers for `machine`.
    public static func result(_ machine: CloudV2Machine, created: Bool? = nil) -> [String: ActionResultValue] {
        var fields: [String: ActionResultValue] = [
            "machine_id": .string(machine.id), "title": .string(machine.name), "status": .string(machine.state),
            "target": .string("machine:\(machine.id)"), "provider": .string("cloud-v2"),
        ]
        if let created { fields["created"] = .bool(created) }
        return fields
    }
}

extension CloudV2MachineFlow {
    /// Whether `word` (`--provider`) names Cloud v2 (`AgentPaneCloudMachines.Provider(argument:)` reads the same).
    nonisolated static func isCloudV2(_ word: String?) -> Bool {
        switch word?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case nil, "", "cloud", "cloud-v2", "v2": true
        default: false
        }
    }
}

/// What New Cloud Machine and New Cloud Workspace say.
extension CloudV2MachineFlow {
    public nonisolated static var creating: String {
        String(localized: "cloud.v2.create.progress", defaultValue: "Creating a Cloud machine…", table: "Cloud", bundle: .localizedModule)
    }

    public nonisolated static var createdTitle: String {
        String(localized: "cloud.v2.create.doneTitle", defaultValue: "Cloud Machine Created", table: "Cloud", bundle: .localizedModule)
    }

    public nonisolated static func createdBody(_ name: String) -> String {
        String(format: String(localized: "cloud.v2.create.doneBody", defaultValue: "%@ is starting. It is in your machine list.", table: "Cloud", bundle: .localizedModule), name)
    }

    public nonisolated static func unknownProvider(_ provider: String) -> String {
        String(format: String(localized: "cloud.v2.create.unknownProvider", defaultValue: "This build makes Cloud machines only, not %@ ones. Leave out --provider, or pass --provider cloud.", table: "Cloud", bundle: .localizedModule), provider)
    }

    public nonisolated static func unsupportedOption(_ option: String) -> String {
        // retry-prompt-ok: the command is rejected before any request, so the person must remove the named option.
        String(format: String(localized: "cloud.v2.create.unsupportedOption", defaultValue: "Cloud machines don't take %@. Leave it out and try again.", table: "Cloud", bundle: .localizedModule), option)
    }

    public nonisolated static func unknownSize(_ size: String) -> String {
        String(format: String(localized: "cloud.v2.create.unknownSize", defaultValue: "%@ is not a Cloud machine size. Use sm, md, lg, xl or 2xl.", table: "Cloud", bundle: .localizedModule), size)
    }

    public nonisolated static func noSuchMachine(_ id: String) -> String {
        String(format: String(localized: "cloud.v2.workspace.noSuchMachine", defaultValue: "%@ is not one of your Cloud machines, or it failed. `cmux cloud list-machines` lists them.", table: "Cloud", bundle: .localizedModule), id)
    }
}
