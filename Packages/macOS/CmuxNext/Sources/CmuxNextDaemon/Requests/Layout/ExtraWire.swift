import Foundation

/// Capability-gated sender for additive layout-race wire fields (`expected_layout_revision`, `sizing`, `close_sizing`).
enum ExtraWire {
    static func supports(_ capability: DaemonCapability, on connection: DaemonConnection) async -> Bool {
        await connection.identity?.supports(capability.rawValue) == true
    }

    private static func resolve(
        expectedLayoutRevision: UInt64?,
        sizing: SplitSizingPolicy?,
        closeSizing: CloseSizingPolicy?,
        on connection: DaemonConnection
    ) async -> (UInt64?, SplitSizingPolicy?, CloseSizingPolicy?) {
        guard expectedLayoutRevision != nil || sizing != nil || closeSizing != nil else { return (nil, nil, nil) }
        let identity = await connection.identity
        let rev = identity?.supports(DaemonCapability.layoutRevisionFence.rawValue) == true ? expectedLayoutRevision : nil
        let sz = identity?.supports(DaemonCapability.splitSizingPolicy.rawValue) == true ? sizing : nil
        let csz = identity?.supports(DaemonCapability.closeSizingPolicy.rawValue) == true ? closeSizing : nil
        return (rev, sz, csz)
    }

    static func send<R: DaemonRequest>(
        _ base: R,
        expectedLayoutRevision: UInt64? = nil,
        sizing: SplitSizingPolicy? = nil,
        closeSizing: CloseSizingPolicy? = nil,
        on connection: DaemonConnection
    ) async throws -> R.Response {
        let (rev, sz, csz) = await resolve(expectedLayoutRevision: expectedLayoutRevision, sizing: sizing,
                                           closeSizing: closeSizing, on: connection)
        guard rev != nil || sz != nil || csz != nil else { return try await connection.request(base) }
        return try await connection.request(RequestWithExtras(base: base, expectedLayoutRevision: rev, sizing: sz, closeSizing: csz))
    }

    static func sendNew<R: DaemonRequest>(
        _ base: R,
        expectedLayoutRevision: UInt64? = nil,
        sizing: SplitSizingPolicy? = nil,
        closeSizing: CloseSizingPolicy? = nil,
        on connection: DaemonConnection
    ) async throws -> R.Response {
        let (rev, sz, csz) = await resolve(expectedLayoutRevision: expectedLayoutRevision, sizing: sizing,
                                           closeSizing: closeSizing, on: connection)
        guard rev != nil || sz != nil || csz != nil else { return try await connection.requestNew(base) }
        return try await connection.requestNew(RequestWithExtras(base: base, expectedLayoutRevision: rev, sizing: sz, closeSizing: csz))
    }

    static func sanitize(_ split: ConversationTabSplit?, on identity: DaemonIdentity?) -> ConversationTabSplit? {
        guard var split, identity?.supports(DaemonCapability.splitSizingPolicy.rawValue) != true else { return split }
        split.sizing = nil
        return split
    }
}
