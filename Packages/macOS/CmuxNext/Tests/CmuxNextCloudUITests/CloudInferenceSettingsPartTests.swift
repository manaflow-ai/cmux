@testable import CmuxNextCloudUI
import CmuxNextPages
import CmuxNextPageContract
import Foundation
import Testing

/// Settings > Cloud > Included models: agreeing to shared-data mode, for oneself or for a team, takes the page's
/// person check; going back to zero data retention takes any input.
@MainActor @Suite struct CloudInferenceSettingsPartTests {
    actor Calls {
        var seen: [String] = []
        func note(_ text: String) { seen.append(text) }
    }

    static let context = PageCallContext(page: "cmux.settings")
    static let personOnly = PageError(code: "cmux.test.person_only", message: "the person's own click only")

    func part(calls: Calls, signedIn: Bool = true, person: Bool, put: (Int, String) = (200, "{}")) -> CloudInferenceSettingsPart {
        let inference = CloudIncludedInference { method, path, body in
            await calls.note("\(method) \(path)" + (body.map { " " + String(decoding: $0, as: UTF8.self) } ?? ""))
            return method == "PUT" ? (put.0, Data(put.1.utf8)) : (200, Data(#"{"state":"included","tier":"zdr"}"#.utf8))
        }
        return CloudInferenceSettingsPart(inference: inference, signedIn: { signedIn }) { _ in if !person { throw Self.personOnly } }
    }

    @Test func getAnswersTheStatus() async throws {
        let calls = Calls()
        let status = try await part(calls: calls, person: false).call(CloudInferenceSettingsPart.getOp, params: .object([:]), context: Self.context)
        #expect(status == ["state": "included", "tier": "zdr"])
        #expect(await calls.seen == ["GET v1/model-route/inference"])
    }

    @Test(arguments: ["agree", "agree:team", "team:on"]) func wideningWithoutThePersonsGestureIsRefusedBeforeAnythingIsSent(change: String) async {
        let calls = Calls()
        await #expect(throws: Self.personOnly) {
            _ = try await part(calls: calls, person: false).call(CloudInferenceSettingsPart.setOp, params: ["change": .string(change)], context: Self.context)
        }
        #expect(await calls.seen.isEmpty)
    }

    @Test func thePersonsGestureAgreesAndAnswersTheStatusAfter() async throws {
        let calls = Calls()
        let status = try await part(calls: calls, person: true).call(CloudInferenceSettingsPart.setOp, params: ["change": "agree"], context: Self.context)
        #expect(status["state"]?.stringValue == "included")
        #expect(await calls.seen == [#"PUT v1/model-route/retention {"consent":true}"#, "GET v1/model-route/inference"])
    }

    @Test(arguments: [("revoke", #"{"consent":false}"#), ("team:off", #"{"team_enabled":false}"#)])
    func narrowingNeedsNoGesture(change: String, body: String) async throws {
        let calls = Calls()
        _ = try await part(calls: calls, person: false).call(CloudInferenceSettingsPart.setOp, params: ["change": .string(change)], context: Self.context)
        #expect(await calls.seen == ["PUT v1/model-route/retention \(body)", "GET v1/model-route/inference"])
    }

    @Test func oneAdminPressSendsBothChoicesWithoutLeavingAnAgreementGesture() async throws {
        let calls = Calls()
        var person = true
        let inference = CloudIncludedInference { method, path, body in
            await calls.note("\(method) \(path)")
            if method == "PUT" {
                let choice = try JSONValue.parse(#require(body))
                #expect(choice == ["team_enabled": true, "consent": true])
            }
            return (200, Data(#"{"state":"included"}"#.utf8))
        }
        let part = CloudInferenceSettingsPart(inference: inference, signedIn: { true }) { _ in
            guard person else { throw Self.personOnly }
            person = false
        }
        _ = try await part.call(CloudInferenceSettingsPart.setOp, params: ["change": "agree:team"], context: Self.context)
        await #expect(throws: Self.personOnly) {
            _ = try await part.call(CloudInferenceSettingsPart.setOp, params: ["change": "agree"], context: Self.context)
        }
        #expect(await calls.seen == ["PUT v1/model-route/retention", "GET v1/model-route/inference"])
    }

    @Test func aTeamToggleDoesNotAuthorizePersonalConsent() async throws {
        let calls = Calls()
        var person = true
        let inference = CloudIncludedInference { method, path, _ in
            await calls.note("\(method) \(path)")
            return (200, Data("{}".utf8))
        }
        let part = CloudInferenceSettingsPart(inference: inference, signedIn: { true }) { _ in
            guard person else { throw Self.personOnly }
            person = false
        }
        _ = try await part.call(CloudInferenceSettingsPart.setOp, params: ["change": "team:on"], context: Self.context)
        await #expect(throws: Self.personOnly) {
            _ = try await part.call(CloudInferenceSettingsPart.setOp, params: ["change": "agree"], context: Self.context)
        }
        #expect(await calls.seen == ["PUT v1/model-route/retention", "GET v1/model-route/inference"])
    }

    @Test func anUnknownChangeAndSignedOutSendNothing() async {
        let calls = Calls()
        await #expect(throws: PageError.invalidParams("change is agree, agree:team, revoke, team:on or team:off")) {
            _ = try await part(calls: calls, person: true).call(CloudInferenceSettingsPart.setOp, params: ["change": "overage"], context: Self.context)
        }
        await #expect(throws: CloudInferenceSettingsPart.unavailable) {
            _ = try await part(calls: calls, signedIn: false, person: true).call(CloudInferenceSettingsPart.getOp, params: .object([:]), context: Self.context)
        }
        await #expect(throws: CloudInferenceSettingsPart.unavailable) {
            _ = try await part(calls: calls, signedIn: false, person: true).call(CloudInferenceSettingsPart.setOp, params: ["change": "revoke"], context: Self.context)
        }
        #expect(await calls.seen.isEmpty)
    }

    @Test func aBackendRefusalReachesThePageInItsOwnWords() async {
        let calls = Calls()
        let refused = part(calls: calls, person: true, put: (403, #"{"error":"only a team admin can change this","code":"inference.team_admin_required"}"#))
        await #expect(throws: PageError(code: "inference.team_admin_required", message: "only a team admin can change this")) {
            _ = try await refused.call(CloudInferenceSettingsPart.setOp, params: ["change": "team:on"], context: Self.context)
        }
    }
}
