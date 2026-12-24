import CmuxNextTabs
import Testing

struct AgentTabMapCandidateIDsTests {
    private final class DummyView {}

    @Test("candidateIDs(for:aliases:) returns direct key and bidirectional aliases by object identity")
    func findsDirectAndAliasedKeys() {
        let viewA = DummyView()
        let viewB = DummyView()
        let viewMissing = DummyView()

        var views = AgentTabMap<DummyView>()
        views[AgentTabKey(machine: "local", key: "tab-live")] = viewA
        views[AgentTabKey(machine: "local", key: "tab-other")] = viewB

        var aliases = AgentTabMap<String>()
        aliases[AgentTabKey(machine: "local", key: "tab-provisional")] = "tab-live"
        aliases[AgentTabKey(machine: "local", key: "tab-live")] = "tab-forward"

        let idsA = Set(views.candidateIDs(for: viewA, aliases: aliases))
        #expect(idsA == ["tab-live", "tab-provisional", "tab-forward"])

        let idsB = Set(views.candidateIDs(for: viewB, aliases: aliases))
        #expect(idsB == ["tab-other"])

        #expect(views.candidateIDs(for: viewMissing, aliases: aliases).isEmpty)
    }
}
