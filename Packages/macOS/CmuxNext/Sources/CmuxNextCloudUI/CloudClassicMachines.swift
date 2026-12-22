public import CmuxNextCloud
import CmuxNextDaemon
public import Foundation

/// The signed-in person's cmux Cloud classic VMs, through the daemon's `cloud.classic.vm` (cmux-cloud-api
/// `classic.rs`: classic cmux.com's `/api/vm` with the Stack session classic and cmux NEXT share). Rust sends and reads
/// each route; this type only forwards.
public nonisolated struct CloudClassicVMs: Sendable {
    /// One `classic.vm` call: its args in, its answer body out (``CloudDaemon/daemon(_:_:timeout:auth:tail:)``).
    public typealias Call = @Sendable (_ args: [String: any Sendable], _ timeout: Duration) async throws -> Data

    /// One classic VM as the list answers it: classic's status word and the composer's stage for it.
    public struct VM: Decodable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var status: String
        public var stage: String
        public init(id: String, name: String, status: String, stage: String) {
            (self.id, self.name, self.status, self.stage) = (id, name, status, stage)
        }
    }

    /// The account's VMs, and the memory sizes (MB) its plan may create.
    public struct Listing: Decodable, Equatable, Sendable {
        public var machines: [VM]
        public var memoryOptionsMb: [Int]?
        public init(machines: [VM], memoryOptionsMb: [Int]? = nil) { (self.machines, self.memoryOptionsMb) = (machines, memoryOptionsMb) }
    }

    /// A route to a classic VM's daemon this build can dial (trusted carrier: no token).
    public struct Attach: Decodable, Equatable, Sendable {
        public var route: String
        public var session: String
        public init(route: String, session: String) { (self.route, self.session) = (route, session) }
    }

    private let call: Call

    public init(call: @escaping Call) { self.call = call }

    public func list() async throws -> Listing {
        try JSONDecoder().decode(Listing.self, from: await call(["verb": "list"], .seconds(25)))
    }

    /// Makes a VM. `key` names one press of Create: a repeat with it never makes (or bills) a second VM.
    public func create(name: String?, memoryMb: Int?, key: String) async throws -> VM {
        var args: [String: any Sendable] = ["verb": "create", "idempotency_key": key]
        if let name, !name.isEmpty { args["name"] = name }
        if let memoryMb { args["memory_mb"] = memoryMb }
        return try JSONDecoder().decode(VM.self, from: await call(args, .seconds(310)))
    }

    public func resume(_ id: String) async throws { _ = try await call(["verb": "resume", "id": id], .seconds(70)) }
    public func pause(_ id: String) async throws { _ = try await call(["verb": "pause", "id": id], .seconds(70)) }
    public func delete(_ id: String) async throws { _ = try await call(["verb": "delete", "id": id], .seconds(70)) }
    public func rename(_ id: String, to name: String) async throws {
        _ = try await call(["verb": "rename", "id": id, "name": name], .seconds(30))
    }

    public func attach(_ id: String, deviceFingerprint: String) async throws -> Attach {
        try JSONDecoder().decode(Attach.self, from: await call(["verb": "attach", "id": id, "device_fingerprint": deviceFingerprint], .seconds(30)))
    }

    /// This Mac's tunnel into the account's private classic network: the wg-quick config, `PrivateKey` blank.
    public func enroll(publicKey: String, deviceID: String, deviceFingerprint: String, deviceName: String) async throws -> String {
        struct Reply: Decodable { var clientConfig: String }
        let args: [String: any Sendable] = ["verb": "enroll", "client_public_key": publicKey, "device_id": deviceID,
                                            "device_fingerprint": deviceFingerprint, "tunnel_purpose": "terminal",
                                            "device_name": deviceName]
        return try JSONDecoder().decode(Reply.self, from: await call(args, .seconds(30))).clientConfig
    }
}

extension CloudClassicVMs {
    /// The person's classic VMs as the signed-in person of `auth`, for the active team.
    @MainActor public init(auth: CloudAuth, configuration: CloudConfiguration) {
        let daemon = CloudDaemon.classic(configuration: configuration, tokens: { try await auth.tokens() },
                                         teamID: { await auth.teamID }, machineIO: auth.machineIO)
        self.init { args, timeout in try await daemon.daemon("classic.vm", args, timeout: timeout + .seconds(10), auth: "stack") }
    }
}
