@testable import CmuxNextControl
import Testing

struct BrowserTabLeasesPerfTests {
    @Test func ownTabAcquireAndScopedReleasePreserveExactOrdering() async {
        let start = ContinuousClock().now
        let leases = BrowserTabLeases(ttl: .seconds(300), now: { start })

        #expect(await leases.acquire("t1", for: "chief", opened: true) == nil)
        #expect(await leases.acquire("t2", for: "chief", opened: true) == nil)
        #expect(await leases.acquire("t3", for: "chief", opened: true) == nil)
        // Re-acquiring the newest tab hits the fast path without duplicating or reordering.
        #expect(await leases.acquire("t3", for: "chief", opened: true) == nil)
        // Re-acquiring an older tab promotes it to newest.
        #expect(await leases.acquire("t1", for: "chief", opened: true) == nil)

        #expect(await leases.ownTab(of: "chief", among: ["t2", "t3", "t1"]) == "t1")
        #expect(await leases.ownTab(of: "chief", among: ["t2", "t3"]) == "t3")

        // Scoped release partitions opened tabs in a single pass and drops only in-scope leases.
        let released = await leases.release("chief", within: ["t1", "t3"])
        #expect(released.held == ["t1", "t3"])
        #expect(released.opened == ["t3", "t1"])
        #expect(await leases.holder(of: "t1") == nil)
        #expect(await leases.holder(of: "t3") == nil)
        #expect(await leases.holder(of: "t2") == "chief")
        #expect(await leases.ownTab(of: "chief", among: ["t1", "t2", "t3"]) == "t2")
    }
}
