import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Testing

/// New Window opens a separate window (spaces-overhaul-DESIGN.md rule 3): each window lists only its own instance's
/// spaces, a space marked before the daemon reports it keeps its mark, only an instance a window was on can end, and the
/// map round-trips through the window-state document.
@MainActor
struct SpaceInstancesTests {
    let order: [ProfileID] = ["default", "work", "a1", "a2", "b1"]

    func marked() -> SpaceInstances {
        let instances = SpaceInstances()
        instances.assign("a1", to: "A")
        instances.assign("a2", to: "A")
        instances.assign("b1", to: "B")
        return instances
    }

    @Test func eachInstanceListsOnlyItsOwnSpaces() {
        let instances = marked()
        #expect(instances.listed(order, for: nil) == ["default", "work"])
        #expect(instances.listed(order, for: "A") == ["a1", "a2"])
        #expect(instances.listed(order, for: "B") == ["b1"])
        #expect(instances.hidden(order, for: nil) == ["a1", "a2", "b1"])
        #expect(instances.hidden(order, for: "A") == ["default", "work", "b1"])
    }

    @Test func noInstanceHidesNothing() {
        let instances = SpaceInstances()
        #expect(instances.listed(order, for: nil) == order)
        #expect(instances.hidden(order, for: nil).isEmpty)
    }

    @Test func aNewInstanceStartsWithNoSpace() {
        let instances = SpaceInstances() // the first separate window: no mark yet, so its first space is Space 1
        #expect(instances.listed(order, for: "C").isEmpty)
        #expect(instances.hidden(order, for: "C") == Set(order.map(\.rawValue)))
    }

    @Test func aSpaceNotReportedYetKeepsItsMark() {
        let instances = SpaceInstances()
        instances.assign("new", to: "C")
        instances.keep(only: ["default"]) // the daemon has not mirrored it yet
        #expect(instances.instance(of: "new") == "C")
        instances.keep(only: ["default", "new"]) // reported
        instances.keep(only: ["default"]) // then deleted
        #expect(instances.instance(of: "new") == nil)
    }

    @Test func onlyAnInstanceAWindowWasOnEnds() {
        let instances = marked()
        #expect(instances.ended(live: ["A"]).isEmpty) // B's window is still opening: it never had one
        #expect(instances.ended(live: ["A", "B"]).isEmpty)
        #expect(Set(instances.ended(live: ["B"])) == ["a1", "a2"]) // A's last window went
        #expect(instances.ended(live: ["B"]).isEmpty) // once
    }

    @Test func aSavedInstanceCanEndAfterTheLaunch() {
        let instances = SpaceInstances()
        instances.load(["a1": "A"])
        #expect(instances.ended(live: []) == ["a1"]) // no restored window is on it
    }

    @Test func theDocumentKeepsTheMap() throws {
        var document = WindowStateDocument()
        let empty = String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
        #expect(!empty.contains("space_instances")) // an empty map writes nothing
        document.spaceInstances = ["a1": "A"]
        let decoded = try JSONDecoder().decode(WindowStateDocument.self, from: JSONEncoder().encode(document))
        #expect(decoded.spaceInstances == ["a1": "A"])
    }
}
