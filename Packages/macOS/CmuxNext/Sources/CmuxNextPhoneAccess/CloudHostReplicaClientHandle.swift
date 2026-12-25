public import Foundation

/// Status fields of `cloud-host-replica-status` read by ``CloudHostReplicaFollower``.
public nonisolated struct CloudHostReplicaStatus: Sendable, Equatable {
    public var state: String
    public var purgePending: Bool?

    public init(state: String, purgePending: Bool? = nil) {
        self.state = state
        self.purgePending = purgePending
    }
}

/// Lease payload passed to `cloud-host-replica-set` by ``CloudHostReplicaFollower``.
public nonisolated struct CloudHostReplicaLeaseRequest: Sendable, Equatable {
    public var apiBaseURL: String
    public var installToken: String
    public var expiresAt: UInt64
    public var clientVersion: String?
    public var hostName: String

    public init(apiBaseURL: String, installToken: String, expiresAt: UInt64,
                clientVersion: String? = nil, hostName: String) {
        self.apiBaseURL = apiBaseURL
        self.installToken = installToken
        self.expiresAt = expiresAt
        self.clientVersion = clientVersion
        self.hostName = hostName
    }
}

/// Narrow daemon replica connection handle so `CmuxNextPhoneAccess` does not depend on `CmuxNextDaemon`.
public nonisolated struct CloudHostReplicaClientHandle: Equatable, Sendable {
    public let id: ObjectIdentifier
    public let status: @Sendable () async throws -> CloudHostReplicaStatus
    public let set: @Sendable (CloudHostReplicaLeaseRequest) async throws -> Void
    public let clear: @Sendable (_ purge: Bool) async throws -> Void

    public init(id: ObjectIdentifier,
                status: @escaping @Sendable () async throws -> CloudHostReplicaStatus,
                set: @escaping @Sendable (CloudHostReplicaLeaseRequest) async throws -> Void,
                clear: @escaping @Sendable (_ purge: Bool) async throws -> Void) {
        self.id = id
        self.status = status
        self.set = set
        self.clear = clear
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}
