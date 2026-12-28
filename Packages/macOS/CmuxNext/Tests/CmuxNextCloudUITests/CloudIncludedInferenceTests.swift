@testable import CmuxNextCloudUI
import CmuxNextPageContract
import Foundation
import Testing

/// Included models: which request a page's word becomes, and the backend's answers passed through.
@Suite struct CloudIncludedInferenceTests {
    actor Calls {
        var seen: [String] = []
        func note(_ method: String, _ path: String, _ body: Data?) {
            seen.append("\(method) \(path)" + (body.map { " " + String(decoding: $0, as: UTF8.self) } ?? ""))
        }
    }

    nonisolated struct Down: Error {}

    static let status = #"{"state":"included","tier":"zdr","offer":[{"id":"included:m","name":"M","rank":0}],"retention":{"available":true,"active":false,"retained_multiplier":3},"later_field":{"x":1}}"#

    /// A backend that answers each `METHOD path` with a status and body; anything else is a transport failure.
    func backend(_ answers: [String: (Int, String)], calls: Calls = Calls()) -> CloudIncludedInference {
        CloudIncludedInference { method, path, body in
            await calls.note(method, path, body)
            guard let answer = answers["\(method) \(path)"] else { throw Down() }
            return (answer.0, Data(answer.1.utf8))
        }
    }

    @Test func eachChangeSendsOnlyTheChosenRetentionFields() {
        #expect(CloudIncludedInference.Change.agree.body == ["consent": true])
        #expect(CloudIncludedInference.Change(rawValue: "agree:team")?.body == ["consent": true, "team_enabled": true])
        #expect(CloudIncludedInference.Change.revoke.body == ["consent": false])
        #expect(CloudIncludedInference.Change(rawValue: "team:on")?.body == ["team_enabled": true])
        #expect(CloudIncludedInference.Change(rawValue: "team:off")?.body == ["team_enabled": false])
        #expect(CloudIncludedInference.Change.allCases.filter(\.widens) == [.agree, .agreeTeam, .teamOn])
        #expect(CloudIncludedInference.Change(rawValue: "overage") == nil)
    }

    @Test func theStatusIsTheBackendsAnswerWithFieldsTheAppDoesNotKnow() async throws {
        let answer = try await backend(["GET v1/model-route/inference": (200, Self.status)]).status()
        #expect(answer == (try JSONValue.parse(Data(Self.status.utf8))))
        #expect(answer["later_field"]?["x"]?.intValue == 1)
    }

    @Test func aChangeIsPutThenTheStatusIsReadAgain() async throws {
        let calls = Calls()
        let answer = try await backend(["PUT v1/model-route/retention": (200, #"{"active":true}"#), "GET v1/model-route/inference": (200, Self.status)], calls: calls).set(.agree)
        #expect(await calls.seen == [#"PUT v1/model-route/retention {"consent":true}"#, "GET v1/model-route/inference"])
        #expect(answer["state"]?.stringValue == "included")
    }

    @Test func onlyAnActiveAgreementCanRequestDeviceVerificationBeforeStatusRefresh() async throws {
        for change in CloudIncludedInference.Change.allCases {
            let calls = Calls()
            let api = CloudIncludedInference(verify: { await calls.note("verify", "device", nil) }) { method, path, _ in
                await calls.note(method, path, nil)
                return (200, Data(#"{"active":true,"hardware_attestation_required":true}"#.utf8))
            }
            _ = try await api.set(change)
            let checks = (change == .agree || change == .agreeTeam) ? ["verify device"] : []
            #expect(await calls.seen == ["PUT v1/model-route/retention"] + checks + ["GET v1/model-route/inference"])
        }
        for saved in [#"{"active":false,"hardware_attestation_required":true}"#, #"{"active":true}"#] {
            let api = CloudIncludedInference(verify: { Issue.record("Device verification was not required") }) { _, _, _ in (200, Data(saved.utf8)) }
            _ = try await api.set(.agree)
        }
    }

    @Test func aRefusedChangeThrowsTheBackendsWordsAndReadsNothing() async {
        let calls = Calls()
        let refused = backend(["PUT v1/model-route/retention": (403, #"{"error":{"code":"inference.team_admin_required","message":"only a team admin can change this"}}"#)], calls: calls)
        await #expect(throws: CloudIncludedInference.Refusal(status: 403, code: "inference.team_admin_required", message: "only a team admin can change this")) {
            _ = try await refused.set(.teamOn)
        }
        #expect(await calls.seen.count == 1)
        // The control plane's own shape: the words as `error`, the code beside them.
        #expect(throws: CloudIncludedInference.Refusal(status: 409, code: "x.y", message: "no")) {
            _ = try CloudIncludedInference.object((409, Data(#"{"error":"no","code":"x.y"}"#.utf8)))
        }
        #expect(throws: CloudIncludedInference.Refusal(status: 200)) { _ = try CloudIncludedInference.object((200, Data("[]".utf8))) }
    }

    @Test func accountUsagePassesThroughAndAFailedReadIsNothing() async throws {
        let usage = #"{"version":"v9","bars":[{"kind":"inference_zdr","used":1.5,"limit":8}],"credits":[],"packs":[{"id":"pack_10"}],"can_buy":true}"#
        #expect(await backend(["GET v1/account/usage": (200, usage)]).accountUsage() == (try JSONValue.parse(Data(usage.utf8))))
        #expect(await backend([:]).accountUsage() == nil)
        #expect(await backend(["GET v1/account/usage": (404, "")]).accountUsage() == nil)
        #expect(await backend(["GET v1/account/usage": (200, #"{"state":"unavailable","reason":"signed_out"}"#)]).accountUsage() == nil)
    }

    @Test func aPacksPaymentPageOrNothingWhereNoneIsSold() async throws {
        let portal = URL(string: "https://cmux.example.test/dashboard/billing")!
        let calls = Calls()
        let sold = backend(["POST v1/model-route/credits/checkout": (200, #"{"id":"cs_test_1","url":"https://checkout.stripe.com/c/pay/cs_test_1"}"#)], calls: calls)
        #expect(await sold.checkoutURL(pack: "pack_25", returnTo: portal)?.absoluteString == "https://checkout.stripe.com/c/pay/cs_test_1")
        #expect(await sold.checkoutURL(pack: "pack_minutes_25", returnTo: portal)?.absoluteString == "https://checkout.stripe.com/c/pay/cs_test_1")
        let bodies = await calls.seen.map { $0.dropFirst("POST v1/model-route/credits/checkout ".count) }
        try #require(bodies.count == 2)
        let sent = bodies[0]
        #expect(try JSONValue.parse(Data(sent.utf8)) == ["kind": "inference", "pack": "pack_25", "success_url": .string(portal.absoluteString), "cancel_url": .string(portal.absoluteString)])
        let minutesSent = bodies[1]
        #expect(try JSONValue.parse(Data(minutesSent.utf8)) == ["kind": "machine_minutes", "pack": "pack_minutes_25", "success_url": .string(portal.absoluteString), "cancel_url": .string(portal.absoluteString)])

        let notSold = backend(["POST v1/model-route/credits/checkout": (403, #"{"error":"purchases are not available here","code":"credits.purchases_unavailable"}"#)])
        #expect(await notSold.checkoutURL(pack: "pack_25", returnTo: portal) == nil)
        #expect(await backend(["POST v1/model-route/credits/checkout": (200, #"{"url":"http://checkout.example.test/x"}"#)]).checkoutURL(pack: "pack_25", returnTo: portal) == nil)
        #expect(await backend([:]).checkoutURL(pack: "pack_25", returnTo: portal) == nil)
    }
}
