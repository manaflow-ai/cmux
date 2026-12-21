@testable import CmuxNextOnboarding
import Testing

/// Contract: the Set Up card's Chief form ("Chief needs Claude Code to answer") asks only for a Chief that answers
/// through the person's own Claude Code, and Hide keeps it away while Claude Code lacks the same thing (cmux#84215:
/// a ChatGPT subscriber whose Chief runs on Codex saw it, and Hide brought it back on the next launch). Values
/// only: no app, acpmux, network or sleep; the whole suite runs in milliseconds.
@Suite struct ChiefAgentCardContractTests {
    typealias Need = ChiefAgentCard.Need

    @Test func aChiefOnAnotherEngineNeverAsksForClaudeCode() {
        for harness in ["codex", "gemini", "opencode", "amp", "claude-cr", "claude-sr2"] {
            for need in Need.allCases {
                #expect(ChiefAgentCard.shown(need: need, usesRoute: false, harness: harness, cloud: false, hidden: nil) == nil,
                        "a Chief on \(harness) answers without Claude Code (\(need))")
            }
        }
    }

    @Test func aChiefOnClaudeCodeAsksWhileItLacksSomething() {
        for harness in [nil, "", "claude"] as [String?] {
            for need in Need.allCases {
                #expect(ChiefAgentCard.shown(need: need, usesRoute: false, harness: harness, cloud: false, hidden: nil) == need)
            }
            #expect(ChiefAgentCard.shown(need: nil, usesRoute: false, harness: harness, cloud: false, hidden: nil) == nil,
                    "no lack, or no evidence of one: no card")
        }
    }

    @Test func aCloudChiefOrAConfiguredRouteNeverAsks() {
        #expect(ChiefAgentCard.shown(need: .install, usesRoute: false, harness: nil, cloud: true, hidden: nil) == nil)
        #expect(ChiefAgentCard.shown(need: .signIn, usesRoute: true, harness: nil, cloud: false, hidden: nil) == nil)
    }

    @Test func hideLastsForTheStateItWasHiddenIn() {
        #expect(ChiefAgentCard.shown(need: .signIn, usesRoute: false, harness: nil, cloud: false, hidden: .signIn) == nil)
        #expect(ChiefAgentCard.shown(need: .install, usesRoute: false, harness: "claude", cloud: false, hidden: .install) == nil)
        #expect(ChiefAgentCard.shown(need: .signIn, usesRoute: false, harness: nil, cloud: false, hidden: .install) == .signIn,
                "a new lack asks again")
    }

    @Test func theEngineRuleNamesClaudeCodeOnly() {
        #expect(ChiefAgentCard.runsOnClaudeCode(harness: nil))
        #expect(ChiefAgentCard.runsOnClaudeCode(harness: "claude"))
        #expect(!ChiefAgentCard.runsOnClaudeCode(harness: "codex"))
        #expect(Need.allCases.allSatisfy { Need(rawValue: $0.rawValue) == $0 }, "a hidden state survives the save")
    }
}
