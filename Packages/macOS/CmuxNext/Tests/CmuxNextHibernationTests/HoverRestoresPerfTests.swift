@testable import CmuxNextHibernation
import Testing

struct HoverRestoresPerfTests {
    @Test func setBackedOperationsRetireAndLoadingExcludingStayExact() {
        var restores = HoverRestores()
        #expect(!restores.contains("p1"))
        #expect(restores.loading(excluding: ["p1"]) == 0)

        restores.restored("p1")
        restores.restored("p1") // duplicate ignored in O(1)
        restores.restored("p2")
        restores.restored("p3")
        #expect(restores.pages == ["p1", "p2", "p3"])
        #expect(restores.contains("p2"))
        #expect(restores.loading(excluding: ["p1", "p1", "missing"]) == 2)
        #expect(restores.loading(excluding: ["missing"]) == 3)

        // When olderCount <= room, retire returns empty without altering loading.
        #expect(restores.retire(keeping: ["p3"], room: 2).isEmpty)
        #expect(restores.loading.count == 3)

        // Retiring with room 1 returns oldest unkept ("p1") and removes it from loading.
        #expect(restores.retire(keeping: ["p3"], room: 1) == ["p1"])
        #expect(!restores.loading.contains("p1"))
        #expect(restores.loading.contains("p2"))

        // Dropping an absent key is a no-op; dropping an existing key updates both list and set.
        restores.drop("absent")
        #expect(restores.pages == ["p1", "p2", "p3"])
        restores.drop("p2")
        #expect(!restores.contains("p2"))
        #expect(restores.pages == ["p1", "p3"])
    }
}
