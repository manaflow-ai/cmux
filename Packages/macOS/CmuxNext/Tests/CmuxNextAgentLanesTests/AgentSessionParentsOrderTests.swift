@testable import CmuxNextAgentLanes
import CmuxNextDaemon
import Foundation
import Testing

@MainActor
struct AgentSessionParentsOrderTests {
    private static func id(_ session: String, host: String = "install:mac") -> AgentSessionParents.Identity {
        AgentSessionParents.identity(host: host, session: session)
    }

    @Test func fifoOrderUpdatesOnRerecordAndPersistsOldestFirst() throws {
        let suiteName = "cmux.next.tests.AgentSessionParentsOrder.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let parents = AgentSessionParents(defaults: defaults)
        let rootA = Self.id("root-a")
        let rootB = Self.id("root-b")
        let c1 = Self.id("child-1")
        let c2 = Self.id("child-2")
        let c3 = Self.id("child-3")

        parents.record(rootA, of: c1)
        parents.record(rootA, of: c2)
        parents.record(rootA, of: c3)
        #expect(parents.orderedChildren == [c1, c2, c3])

        // Re-recording an existing child with a new parent moves it to the newest tail.
        parents.record(rootB, of: c1)
        #expect(parents.orderedChildren == [c2, c3, c1])
        #expect(parents.parents[c1] == rootB)

        // Duplicate same-parent record and cycle attempts leave order untouched.
        parents.record(rootB, of: c1)
        parents.record(c1, of: rootB)
        #expect(parents.orderedChildren == [c2, c3, c1])

        // Reloading from UserDefaults preserves exact oldest-to-newest order.
        let reloaded = AgentSessionParents(defaults: defaults)
        #expect(reloaded.orderedChildren == [c2, c3, c1])
        #expect(reloaded.parents == parents.parents)
    }

    @Test func evictsOldestChildOnceLimitIsReached() {
        let parents = AgentSessionParents(defaults: nil)
        let root = Self.id("root")
        let limit = AgentSessionParents.limit

        for index in 0..<limit {
            parents.record(root, of: Self.id("child-\(index)"))
        }
        #expect(parents.parents.count == limit)
        #expect(parents.orderedChildren.first == Self.id("child-0"))
        #expect(parents.orderedChildren.last == Self.id("child-\(limit - 1)"))

        // Recording one past limit drops only child-0 in O(1).
        let newest = Self.id("child-\(limit)")
        parents.record(root, of: newest)
        #expect(parents.parents.count == limit)
        #expect(parents.parents[Self.id("child-0")] == nil)
        #expect(parents.parents[Self.id("child-1")] == root)
        #expect(parents.parents[newest] == root)
        #expect(parents.orderedChildren.first == Self.id("child-1"))
        #expect(parents.orderedChildren.last == newest)
    }

    @Test func callerIdentityResolvesUniqueHostAndRejectsAmbiguity() {
        let records = [
            AgentSessionRef(host: "install:mac", session: "other"),
            AgentSessionRef(host: "registry:vm-1", session: "caller"),
            AgentSessionRef(host: "registry:vm-1", session: "caller"),
        ]
        #expect(AgentSessionParents.callerIdentity("caller", in: records) == Self.id("caller", host: "registry:vm-1"))
        #expect(AgentSessionParents.callerIdentity("missing", in: records) == nil)

        let ambiguous = records + [AgentSessionRef(host: "registry:vm-2", session: "caller")]
        #expect(AgentSessionParents.callerIdentity("caller", in: ambiguous) == nil)
        #expect(AgentSessionParents.workspace(of: nil, in: []) == nil)
        #expect(AgentSessionParents.workspace(of: Self.id("caller"), in: []) == nil)
    }
}
