import Testing
@testable import CmuxNextDaemon

/// ``DaemonStore/isConnected`` is the flag a per-machine liveness read checks instead of copying the
/// identity: it is set exactly while the store reads `.connected`, through every connection change.
@MainActor
struct DaemonStoreLivenessTests {
    @Test func theFlagFollowsTheConnectionAndTheIdentity() {
        let store = DaemonStore()
        let identity = DaemonIdentity(generation: "live")
        #expect(!store.isConnected, "connecting")

        _ = DaemonConnectionChange.connected(identity, nil).apply(to: store)
        #expect(store.isConnected, "a handshake")

        _ = DaemonConnectionChange.disconnected("socket closed").apply(to: store)
        #expect(store.identity != nil, "a drop keeps the last identity")
        #expect(!store.isConnected, "a dropped store is not live on its old identity")

        _ = DaemonConnectionChange.connected(identity, nil).apply(to: store)
        store.markFailed("no route")
        #expect(!store.isConnected, "failed")

        _ = DaemonConnectionChange.connected(identity, nil).apply(to: store)
        _ = DaemonConnectionChange.shutdown.apply(to: store)
        #expect(!store.isConnected, "shut down")
    }
}
