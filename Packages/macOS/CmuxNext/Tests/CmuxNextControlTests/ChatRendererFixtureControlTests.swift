@testable import CmuxNextControl
import CmuxNextControl
import CmuxNextSettings
import Testing

@MainActor
@Suite struct ChatRendererFixtureControlTests {
    @Test func disabledDoesNotResolveTheChat() {
        #expect(throws: ControlError.self) {
            try ChatRendererFixtureControl.run(["action": "state"], enabled: false) { _, _ in
                Issue.record("A disabled fixture must not even resolve the target")
                return nil
            }
        }
    }

    @Test func observesThenIsolatesOnlyTheExactDocument() throws {
        var reloads = 0
        let lookup: ChatRendererFixtureControl.Lookup = { tab, session in
            guard tab == "tab-1", session == "owned" else { return nil }
            return .init(browser: 21, document: 3) { reloads += 1; return true }
        }
        var params: [String: JSONValue] = ["tab": "tab-1", "session": "owned", "action": "state"]
        #expect(try ChatRendererFixtureControl.run(params, enabled: true, lookup: lookup) == ["browser": 21, "document": 3])
        params["action"] = "isolate"
        params["browser"] = 21
        params["document"] = 2
        #expect(throws: ControlError.self) { try ChatRendererFixtureControl.run(params, enabled: true, lookup: lookup) }
        params["document"] = 3
        params["browser"] = 22
        #expect(throws: ControlError.self) { try ChatRendererFixtureControl.run(params, enabled: true, lookup: lookup) }
        params["browser"] = 21
        params["session"] = "other"
        #expect(throws: ControlError.self) { try ChatRendererFixtureControl.run(params, enabled: true, lookup: lookup) }
        #expect(reloads == 0)
        params["session"] = "owned"
        #expect(try ChatRendererFixtureControl.run(params, enabled: true, lookup: lookup) == ["browser": 21, "document": 3, "accepted": true])
        #expect(reloads == 1)
    }

    @Test func refusalDoesNotReturnAnAcceptedReceipt() {
        #expect(throws: ControlError.self) {
            try ChatRendererFixtureControl.run(
                ["tab": "tab-1", "session": "owned", "action": "isolate", "browser": 21, "document": 3], enabled: true
            ) { _, _ in .init(browser: 21, document: 3, isolate: { false }) }
        }
    }
}
