/// Live `browser.remoteLocalhost` / `browser.remoteLocalhostWorkspaces` preference read by ``RemoteLocalhostService``
/// without depending on `CmuxNextSettings`.
public nonisolated struct RemoteLocalhostPolicy: Sendable, Hashable {
    public var enabled: Bool
    public var workspaceOverrides: [String: Bool]

    public static let fallback = RemoteLocalhostPolicy(enabled: true, workspaceOverrides: [:])

    public init(enabled: Bool, workspaceOverrides: [String: Bool]) {
        self.enabled = enabled
        self.workspaceOverrides = workspaceOverrides
    }

    /// Whether workspace `id` uses its machine's localhost.
    public func isEnabled(workspace id: String?) -> Bool {
        id.flatMap { workspaceOverrides[$0] } ?? enabled
    }
}

/// Snapshot returned by ``RemoteLocalhostService/report()`` for `debug.remote-localhost`.
public nonisolated struct RemoteLocalhostReport: Sendable, Equatable, Encodable {
    public var ports: [String: UInt16]
    public var enabled: Bool
    public var machines: Int
    public var debugSocket: String?
    public var proxy: [String: Int]
    public var recent: [String]
    public var plans: [String: String]
    public var bound: [String: String?]
    public var cloudEgress: [String: String]

    private enum CodingKeys: String, CodingKey {
        case ports, enabled, machines, proxy, recent, plans, bound
        case debugSocket = "debug_socket"
        case cloudEgress = "cloud_egress"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ports, forKey: .ports)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(machines, forKey: .machines)
        if let debugSocket { try c.encode(debugSocket, forKey: .debugSocket) } else { try c.encodeNil(forKey: .debugSocket) }
        try c.encode(proxy, forKey: .proxy)
        try c.encode(recent, forKey: .recent)
        try c.encode(plans, forKey: .plans)
        var boundContainer = c.nestedContainer(keyedBy: DynamicKey.self, forKey: .bound)
        for (k, v) in bound {
            let key = DynamicKey(stringValue: k)
            if let v { try boundContainer.encode(v, forKey: key) } else { try boundContainer.encodeNil(forKey: key) }
        }
        try c.encode(cloudEgress, forKey: .cloudEgress)
    }

    private struct DynamicKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}
