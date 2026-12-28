import CmuxNextDaemonService
public import Foundation

/// One Cloud v2 machine as the control plane lists it (cloud-ts protocol `MachineInfo`).
public nonisolated struct CloudV2Machine: Sendable, Equatable, Decodable {
    public var id: String
    public var name: String
    /// `sm`, `md`, `lg`, `xl` or `2xl`.
    public var size: String
    /// `creating`, `booting`, `ready`, `busy`, `pausing`, `paused`, `resuming`, `error` or `deleted`.
    public var state: String
    public var createdAt: Double?
    public var lastActiveAt: Double?
    /// A spare the control plane keeps warm, nobody's machine yet.
    public var pooled: Bool?

    public init(id: String, name: String, size: String = "sm", state: String, createdAt: Double? = nil,
                lastActiveAt: Double? = nil, pooled: Bool? = nil) {
        (self.id, self.name, self.size, self.state) = (id, name, size, state)
        (self.createdAt, self.lastActiveAt, self.pooled) = (createdAt, lastActiveAt, pooled)
    }

    /// The machine's stage in the words the composer's machine list uses (`CloudMachineStage`; the Cloud bridge's
    /// `stageOf`, cloud-ts apps/cmux-bridge/src/machines.ts), nil for a deleted one.
    public var stage: String? {
        switch state {
        case "ready", "busy": "ready"
        case "pausing", "paused": "paused"
        case "resuming": "requesting"
        case "creating": "creating"
        case "booting": "booting"
        case "error": "failed"
        default: nil
        }
    }

    /// One of the person's own machines: listed, never a pooled spare or a deleted one.
    public var isListed: Bool { stage != nil && pooled != true }

    /// A machine a new chat can start on: listed and not failed (a paused one wakes for the start).
    public var isUsable: Bool { isListed && stage != "failed" }

    /// `[cpu, memoryMb, diskMb]` of the size (cloud-ts protocol `SIZES`), nil for a size this build does not know.
    public var shape: (cpu: Int, memoryMb: Int, diskMb: Int)? {
        switch size {
        case "sm": (2, 4096, 20480)
        case "md": (4, 8192, 32768)
        case "lg": (8, 16384, 65536)
        case "xl": (16, 32768, 131072)
        case "2xl": (32, 65536, 262144)
        default: nil
        }
    }
}

/// The control plane's machine routes as the signed-in person, for the active team: the person's machines and New
/// Cloud Machine's create, the same routes the Cloud bridge calls (`machines`, `createMachine` of cloud-ts
/// packages/client). ``CloudAccountAPI`` sends them (Rust `owner.account`).
public nonisolated struct CloudV2MachineAPI: Sendable {
    /// One call to the control plane: method, path and JSON body in, HTTP status and body out.
    public typealias Call = @Sendable (_ method: String, _ path: String, _ body: Data?) async throws -> (status: Int, body: Data)

    public static let path = "v1/machines"
    /// The sizes the control plane creates (cloud-ts protocol `MachineSize`).
    public static let sizes = ["sm", "md", "lg", "xl", "2xl"]

    /// The control plane refused: its HTTP status and its own words and code, when it said any.
    public nonisolated struct Refusal: Error, Sendable, Hashable, LocalizedError, CustomStringConvertible {
        public var status: Int
        public var code: String?
        public var message: String?
        public init(status: Int, code: String? = nil, message: String? = nil) { (self.status, self.code, self.message) = (status, code, message) }
        public var errorDescription: String? { description }
        public var description: String {
            if signedOut { return CloudStrings.signInFirst }
            return String(localized: "cloud.v2.requestFailed", defaultValue: "cmux couldn’t complete the Cloud machine request.", table: "Cloud", bundle: .localizedModule)
        }
        /// The person is not signed in (or the sign-in expired).
        public var signedOut: Bool { status == 401 || code == "not_signed_in" }
    }

    private let call: Call

    public init(call: @escaping Call) { self.call = call }

    /// The person's machines, as listed (``CloudV2Machine/isListed``).
    public func list() async throws -> [CloudV2Machine] {
        struct Reply: Decodable { var machines: [CloudV2Machine] }
        return try Self.decode(Reply.self, await call("GET", Self.path, nil)).machines.filter(\.isListed)
    }

    /// Creates a machine of `size` (one of ``sizes``), named `name` or the control plane's next `machine-N`.
    public func create(size: String, name: String?) async throws -> CloudV2Machine {
        struct Reply: Decodable { var machine: CloudV2Machine }
        var body: [String: String] = ["size": size]
        if let name { body["name"] = name }
        return try Self.decode(Reply.self, await call("POST", Self.path, JSONEncoder().encode(body))).machine
    }

    /// The control plane size `argument` names: `sm`..`2xl`, or `small`, `medium`, `large`, `xlarge` (the catalog's
    /// older words). Nil for anything else.
    public static func size(argument: String) -> String? {
        let word = argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if sizes.contains(word) { return word }
        return ["small": "sm", "medium": "md", "large": "lg", "xlarge": "xl", "2xlarge": "2xl"][word]
    }

    /// New Cloud Workspace's machine when none is named: the usable machine last active (classic cmux opened on the
    /// last usable Cloud context), nil when there is none and a new one is made. Only Cloud v2 machines are here: a
    /// classic Cloud VM another provider lists cannot host a chat of the Cloud bridge.
    public static func lastUsable(_ machines: [CloudV2Machine]) -> CloudV2Machine? {
        machines.filter(\.isUsable)
            .max { ($0.lastActiveAt ?? $0.createdAt ?? 0) < ($1.lastActiveAt ?? $1.createdAt ?? 0) }
    }

    static func decode<T: Decodable>(_ type: T.Type, _ reply: (status: Int, body: Data)) throws -> T {
        guard (200..<300).contains(reply.status) else {
            let words = try? JSONDecoder().decode(Words.self, from: reply.body)
            throw Refusal(status: reply.status, code: words?.code, message: words?.error)
        }
        do { return try JSONDecoder().decode(type, from: reply.body) } catch {
            throw Refusal(status: reply.status, message: "unreadable answer: \(error)")
        }
    }

    private struct Words: Decodable { var error: String?; var code: String? }
}
