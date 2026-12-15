@testable import CmuxNextAgentPane
import Foundation
import Testing

/// hang-watch 9d495dc2b4 (hq#58235): `NewTabSparePool.targetIdentity` built an `[AnyHashable]` on every pane layout change,
/// three `swift_dynamicCast` protocol-conformance lookups on the main thread that took 2 s on a loaded Mac. The identity is
/// a plain value now: it compares by its fields and carries no type-erased member.
@MainActor
struct NewTabSpareTargetIdentityTests {
    @Test func identityComparesByItsFields() {
        let pane = NSObject()
        let a = NewTabSpareTarget(pane: ObjectIdentifier(pane), tab: "t1", choicesRevision: 3)
        #expect(a == NewTabSpareTarget(pane: ObjectIdentifier(pane), tab: "t1", choicesRevision: 3))
        #expect(a != NewTabSpareTarget(pane: ObjectIdentifier(pane), tab: "t2", choicesRevision: 3))
        #expect(a != NewTabSpareTarget(pane: ObjectIdentifier(pane), tab: nil, choicesRevision: 3))
        #expect(a != NewTabSpareTarget(pane: ObjectIdentifier(pane), tab: "t1", choicesRevision: 4))
        #expect(a != NewTabSpareTarget(pane: ObjectIdentifier(NSObject()), tab: "t1", choicesRevision: 3))
    }

    @Test func identityHoldsNoTypeErasedMember() {
        let a = NewTabSpareTarget(pane: ObjectIdentifier(NSObject()), tab: nil, choicesRevision: 0)
        for child in Mirror(reflecting: a).children {
            #expect(!(child.value is AnyHashable), "member \(child.label ?? "?") is type erased")
        }
        #expect(Mirror(reflecting: a).children.count == 3)
    }
}
