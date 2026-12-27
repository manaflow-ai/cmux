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
        public var details: ClassicCloudMachineDetails
        public init(id: String, name: String, status: String, stage: String, details: ClassicCloudMachineDetails = .init()) {
            (self.id, self.name, self.status, self.stage, self.details) = (id, name, status, stage, details)
        }

        private enum CodingKeys: String, CodingKey { case id, name, status, stage }

        public init(from decoder: any Decoder) throws {
            let row = try decoder.container(keyedBy: CodingKeys.self)
            // Details of a shape this build does not know leave the machine listed, with the plain menu.
            self.init(id: try row.decode(String.self, forKey: .id), name: try row.decode(String.self, forKey: .name),
                      status: try row.decode(String.self, forKey: .status), stage: try row.decode(String.self, forKey: .stage),
                      details: (try? ClassicCloudMachineDetails(from: decoder)) ?? .init())
        }
    }

    /// The account's VMs, and its plan's limits.
    public struct Listing: Decodable, Equatable, Sendable {
        public var machines: [VM]
        public var limits: ClassicCloudLimits?
        public init(machines: [VM], limits: ClassicCloudLimits? = nil) { (self.machines, self.limits) = (machines, limits) }

        private enum CodingKeys: String, CodingKey { case machines, limits }

        public init(from decoder: any Decoder) throws {
            let listing = try decoder.container(keyedBy: CodingKeys.self)
            self.init(machines: try listing.decode([VM].self, forKey: .machines), limits: try? listing.decodeIfPresent(ClassicCloudLimits.self, forKey: .limits))
        }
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

    /// Makes the VM `request` asks for, a fork of its source when it names one. `key` names one press of Create: a repeat
    /// with it never makes (or bills) a second VM.
    func make(_ request: ClassicCloudCreateRequest, key: String) async throws -> VM {
        var args: [String: any Sendable] = ["verb": request.source == nil ? "create" : "fork", "idempotency_key": key]
        if let name = request.name, !name.isEmpty { args["name"] = name }
        if let source = request.source {
            args["id"] = source.id
        } else {
            if let memoryMb = request.memoryMb { args["memory_mb"] = memoryMb }
            if let network = request.network, network.mode != .full { args["network_policy"] = network.argument }
            if request.keepsAgentsUpdated { args["agent_updates"] = "latest" }
        }
        return try JSONDecoder().decode(VM.self, from: await call(args, .seconds(310)))
    }

    func openBrowser(_ id: String) async throws {
        _ = try await call(["verb": "open_browser", "id": id], .seconds(85))
    }

    public func resume(_ id: String) async throws { _ = try await call(["verb": "resume", "id": id], .seconds(70)) }
    public func pause(_ id: String) async throws { _ = try await call(["verb": "pause", "id": id], .seconds(70)) }
    public func delete(_ id: String) async throws { _ = try await call(["verb": "delete", "id": id], .seconds(70)) }
    public func rename(_ id: String, to name: String) async throws {
        _ = try await call(["verb": "rename", "id": id, "name": name], .seconds(30))
    }

    public func restart(_ id: String) async throws { _ = try await call(["verb": "restart", "id": id], .seconds(190)) }

    /// Saves the machine's disk as a checkpoint; its id.
    public func checkpoint(_ id: String, key: String) async throws -> String? {
        struct Reply: Decodable { var snapshotId: String? }
        return try JSONDecoder().decode(Reply.self, from: await call(["verb": "snapshot", "id": id, "idempotency_key": key], .seconds(310))).snapshotId
    }

    public func stats(_ id: String) async throws -> ClassicCloudStats {
        try JSONDecoder().decode(ClassicCloudStats.self, from: await call(["verb": "stats", "id": id], .seconds(30)))
    }

    /// Asks `emails` into team `id`; the addresses that could not be asked.
    func invite(_ emails: [String], team id: String, asAdmin: Bool) async throws -> [String] {
        struct Reply: Decodable { var failed: [String] }
        let args: [String: any Sendable] = ["verb": "invite", "team_id": id, "emails": emails, "role": asAdmin ? "admin" : "member"]
        return try JSONDecoder().decode(Reply.self, from: await call(args, .seconds(40))).failed
    }

    /// A link that joins team `id` as a member for 7 days.
    func inviteLink(team id: String) async throws -> String {
        struct Reply: Decodable { var url: String }
        return try JSONDecoder().decode(Reply.self, from: await call(["verb": "invite_link", "team_id": id], .seconds(40))).url
    }

    /// What each machine's agents used; a server without the reading refuses.
    public func usage() async throws -> ClassicCloudUsage {
        try JSONDecoder().decode(ClassicCloudUsage.self, from: await call(["verb": "usage"], .seconds(25)))
    }

    func resize(_ id: String, _ resize: ClassicCloudResize) async throws {
        _ = try await call(["verb": "resize", "id": id, resize.argument.name: resize.argument.value], .seconds(310))
    }

    /// Reads a machine's network policy, or replaces it when `policy` is given.
    public func network(_ id: String, replacing policy: ClassicCloudNetworkPolicy? = nil) async throws -> ClassicCloudNetworkState {
        var args: [String: any Sendable] = ["verb": "network", "id": id]
        if let policy { args["policy"] = policy.argument }
        return try JSONDecoder().decode(ClassicCloudNetworkState.self, from: await call(args, .seconds(70)))
    }

    public func networkCatalog() async throws -> ClassicCloudNetworkCatalog {
        try JSONDecoder().decode(ClassicCloudNetworkCatalog.self, from: await call(["verb": "network_presets"], .seconds(30)))
    }

    public func keepAgentsUpdated(_ id: String, _ keeps: Bool) async throws {
        _ = try await call(["verb": "agent_updates", "id": id, "setting": keeps ? "latest" : "image"], .seconds(30))
    }

    /// Where Classic opens a machine's port on the account's private network; the desktop's starts the desktop first.
    public func openPort(_ id: String, _ port: Int) async throws -> URL? {
        struct Reply: Decodable { var openUrl: String? }
        return try JSONDecoder().decode(Reply.self, from: await call(["verb": "open_port", "id": id, "port": port], .seconds(160))).openUrl.flatMap(URL.init(string:))
    }

    /// The displays of a desktop machine, by number.
    func displays(_ id: String) async throws -> [Int] {
        struct Reply: Decodable { var displays: [Int] }
        return try JSONDecoder().decode(Reply.self, from: await call(["verb": "displays", "id": id], .seconds(85))).displays
    }

    /// Starts another display on a desktop machine; its number. `request` (a UUID) names one press: a repeat answers the
    /// display the first made.
    func newDisplay(_ id: String, request: String) async throws -> Int {
        struct Reply: Decodable { var created: Int }
        return try JSONDecoder().decode(Reply.self, from: await call(["verb": "new_display", "id": id, "request_id": request], .seconds(85))).created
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
