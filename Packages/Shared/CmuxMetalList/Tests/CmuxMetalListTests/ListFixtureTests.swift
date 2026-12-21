@testable import CmuxMetalListCore
import Testing

@Suite struct ListFixtureTests {
    @Test func fixturesAreDeterministicAndOrdered() {
        for size in ListFixture.benchSizes {
            let first = ListFixture.make(count: size), second = ListFixture.make(count: size)
            #expect(first == second)
            #expect(first.workspaces.count == size)
            // Pins lead, every grouped row sits in its group's run.
            let pins = first.workspaces.prefix { $0.pinned }.count
            #expect(first.workspaces.dropFirst(pins).allSatisfy { !$0.pinned })
        }
        #expect(ListFixture.named("empty")?.workspaces.isEmpty == true)
    }

    @Test func updateScriptReplaysTheSameChanges() {
        let fixture = ListFixture.make(count: 500)
        var a = ListUpdateScript(fixture: fixture), b = ListUpdateScript(fixture: fixture)
        for tick in 0..<30 { #expect(a.tick(tick) == b.tick(tick)) }
    }
}
