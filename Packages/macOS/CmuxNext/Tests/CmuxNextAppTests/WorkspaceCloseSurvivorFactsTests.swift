import CmuxNextWindowRules
import Testing

/// A workspace close asks which window keeps its undo toast (`window_workspace_survivor`) in the press's own turn
/// (`WorkspaceBulkClose.survivor`, the single close's Undo too). The rule needs, per window, only whether a workspace
/// stays; it was sent every open window's whole member list as JSON (about 1,540 ids in a large session) to find one
/// workspace that is not closing.
@Suite struct WorkspaceCloseSurvivorFactsTests {
    /// Two windows of a large session: 1,500 and 40 workspaces.
    private static let windows = [(0..<1_500).map { "w\($0)" }, (0..<40).map { "v\($0)" }]

    @Test func aCloseSendsAtMostOneWorkspaceOfEachWindow() {
        let facts = WindowRules.survivorFacts(Self.windows, closing: ["w7"])
        #expect(facts.count == 2)
        #expect(facts.allSatisfy { $0.count <= 1 }, "every window's whole member list went to the rule: \(facts.map(\.count))")
        #expect(facts.flatMap { $0 }.allSatisfy { $0 != "w7" }, "a closing workspace stood for its window")
    }

    @Test func theAnswerIsTheWholeListsAnswer() {
        let rules = WindowRules()
        let cases: [(Int?, [[String]], [String])] = [
            (0, Self.windows, ["w7"]),
            (0, Self.windows, Self.windows[0]),
            (1, Self.windows, Self.windows[1]),
            (1, Self.windows, Self.windows[0] + Self.windows[1]),
            (nil, Self.windows, ["v0"]),
            (0, [["a"], [], ["b", "c"]], ["a", "b"]),
            (5, [["a"], ["b"]], ["a"]),
        ]
        for (active, windows, closing) in cases {
            #expect(rules.survivor(active: active, members: windows, closing: closing)
                    == rules.survivor(active: active, windows: windows, closing: closing),
                    "active \(String(describing: active)), closing \(closing.count)")
        }
        let facts = WindowRules.survivorFacts([["a"], [], ["b", "c"]], closing: ["a", "b"])
        #expect(facts == [[], [], ["c"]])
    }
}
