import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// A paired phone cannot choose a hosted model's billing and retention mode yet. Existing
/// session summaries and the models reported by those sessions are separate from this catalog.
@Suite struct InferenceModeCatalogTests {
    private func catalog(_ json: String, models: String? = nil) throws -> AgentCatalog {
        func decode(_ text: String) throws -> JSONValue {
            try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        }
        return try AgentCatalog(harnesses: decode(json), models: models.map(decode))
    }

    @Test func requiredChoiceIsSkippedForNewChatsAndSavedPicks() throws {
        let agents = try catalog("""
        {"defaultHarness":"cmux","harnesses":{
          "cmux":{"requiresInferenceMode":true,"particle":true,"endpoint":true},
          "cmux-models":{"requiresInferenceMode":true},
          "claude":{"family":"claude"},"codex":{"family":"codex"}},
         "lastPicks":{"lastAgent":"cmux-models","global":{"harness":"codex","model":"gpt-5.5"},
                      "folders":[{"folder":"/app","harness":"cmux","model":"particle-ai/particle-1"}]}}
        """, models: """
        {"harnesses":[{"harness":"cmux","models":[{"id":"particle-ai/particle-1"}]}]}
        """)
        #expect(Set(agents.harnesses.map(\.id)) == ["claude", "codex"])
        #expect(agents.resolve(.macDefault, folder: "/app")?.harness.id == "codex")
        #expect(agents.resolve(.macDefault, folder: "/app")?.model == "gpt-5.5")
        #expect(agents.resolve(.init(harness: "cmux")) == nil)
        #expect(agents.resolve(.init(model: "particle-ai/particle-1")) == nil)
        #expect(AgentNewChatChoices(catalog: agents, harness: "cmux-models") == nil)
        let choices = try #require(AgentNewChatChoices(catalog: agents, harness: nil, folder: "/app"))
        // The unavailable folder pick falls through to the last usable Mac pick, including its model.
        #expect(choices.harness.id == "codex")
        #expect(choices.switched(to: "cmux") == nil)
        #expect(choices.start(.macDefault) == AgentChatStart(harness: "codex", model: "gpt-5.5"))
    }

    @Test func hiddenDefaultWithNoSavedPickStartsTheVisibleAgent() throws {
        let agents = try catalog("""
        {"defaultHarness":"cmux","harnesses":{
          "cmux":{"requiresInferenceMode":true},"claude":{"family":"claude"}}}
        """)
        let choices = try #require(AgentNewChatChoices(catalog: agents, harness: nil))
        // A bare app-tab start would otherwise ask the Mac for its hidden default again.
        #expect(choices.harness.id == "claude")
        #expect(choices.start(.macDefault) == AgentChatStart(harness: "claude"))
    }

    @Test func noImplicitStartWhenOnlyHostedModelsExist() throws {
        let agents = try catalog(#"{"defaultHarness":"cmux","harnesses":{"cmux":{"requiresInferenceMode":true}}}"#)
        #expect(agents.defaultChoice == nil)
        #expect(agents.resolve(.macDefault) == nil)
        #expect(AgentNewChatChoices(catalog: agents, harness: nil) == nil)
    }

    @Test func customEndpointsOlderMacsAndCloudKeepTheirChoices() throws {
        let agents = try catalog("""
        {"defaultHarness":"cmux","harnesses":{
          "cmux":{"endpoint":true,"particle":true,"model":"particle-ai/particle-1"},
          "cmux-models":{"requiresInferenceMode":false,"particle":true},
          "cloud-v2":{"family":"cloud-v2"},"particle":{"endpoint":true,"particle":true}}}
        """)
        #expect(Set(agents.harnesses.map(\.id)) == ["cmux", "cmux-models", "particle", "cloud-v2"])
        #expect(agents.resolve(.macDefault)?.harness.id == "cmux")
        let choices = try #require(AgentNewChatChoices(catalog: agents, harness: nil))
        #expect(choices.start(.macDefault) == .macDefault)
        #expect(choices.switched(to: "cloud-v2") != nil)
    }

    @Test func preRouteCatalogCannotRestoreStaleChoices() throws {
        let old = Data(#"{"harnesses":[]}"#.utf8)
        #expect((try? JSONDecoder().decode(AgentCatalog.self, from: old)) == nil)
        let current = try catalog(#"{"defaultHarness":"cmux","harnesses":{"cmux":{"requiresInferenceMode":true}}}"#)
        let restored = try JSONDecoder().decode(AgentCatalog.self, from: JSONEncoder().encode(current))
        #expect(restored == current)
        #expect(restored.defaultRequiresInferenceMode)
    }
}
