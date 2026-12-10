import CmuxNextCloud
@testable import CmuxNextCloudUI
import Foundation
import Testing

/// The four Cloud account routes as the app reads them, from the control plane's own answers
/// (cmux-tui/crates/cmux-cloud-api/src/tests/account_routes.json: its handlers' bodies, and a refusal recorded from the
/// dev Worker) through ``CloudAccountAPI`` (the daemon's `cloud.owner.account`, its answer line as cmux-cloud-api
/// writes it) and ``CloudIncludedInference``. cmux-cloud-api's tests replay the same file through the request itself.
@Suite struct CloudAccountRouteFixtureTests {
    /// One answer of the fixture file: the request (its body as JSON text, or nil) and the answer's status and body.
    nonisolated struct Answer: Sendable {
        var method: String
        var path: String
        var request: String?
        var status: Int
        var body: String
    }

    nonisolated static func text(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]), as: UTF8.self)
    }

    /// The fixture file's answers by name.
    static func answers() throws -> [String: Answer] {
        var root = URL(fileURLWithPath: #filePath)
        let file = "cmux-tui/crates/cmux-cloud-api/src/tests/account_routes.json"
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path) {
            let parent = root.deletingLastPathComponent()
            try #require(parent.path != root.path, "no \(file) above \(#filePath)")
            root = parent
        }
        let data = try Data(contentsOf: root.appendingPathComponent(file))
        let fixtures = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var answers: [String: Answer] = [:]
        for entry in try #require(fixtures["answers"] as? [[String: Any]]) {
            let name = try #require(entry["name"] as? String)
            let request: Any? = entry["request"] is NSNull ? nil : entry["request"]
            answers[name] = Answer(method: try #require(entry["method"] as? String), path: try #require(entry["path"] as? String),
                                   request: try request.map(text), status: try #require(entry["status"] as? Int),
                                   body: try text(try #require(entry["body"])))
        }
        return answers
    }

    /// Whether two JSON texts are the same object (key order aside), or both absent.
    nonisolated static func sameJSON(_ one: String?, _ other: String?) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        let parse = { (text: String) in try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary }
        return parse(one) != nil && parse(one) == parse(other)
    }

    /// The app's included-models calls over a daemon that answers each `METHOD path` with that route's answer.
    func inference(_ named: [String: Answer]) -> CloudIncludedInference {
        let byRoute = Dictionary(named.values.map { ("\($0.method) \($0.path)", $0) }, uniquingKeysWith: { first, _ in first })
        let api = CloudAccountAPI(baseURL: URL(string: "https://api.example.test/v1/cloud/v2")!, buildSpace: .nightly,
                                  bearer: { "access-1" }, team: { "team_1" }, run: { input, _ in
            let request = try JSONSerialization.jsonObject(with: input) as? [String: Any]
            let args = request?["args"] as? [String: Any]
            let route = "\(args?["method"] as? String ?? "") \(args?["path"] as? String ?? "")"
            guard request?["call"] as? String == "owner.account", let answer = byRoute[route] else {
                return Data((#"{"ok":false,"error":{"kind":"transport","message":"not a Cloud account route"}}"# + "\n").utf8)
            }
            #expect(Self.sameJSON(args?["body_json"] as? String, answer.request), "\(route)")
            let line: [String: Any] = ["ok": true, "body": ["status": answer.status, "body": answer.body]]
            return try JSONSerialization.data(withJSONObject: line) + Data("\n".utf8)
        })
        return CloudIncludedInference { method, path, body in try await api.send(method, path, body: body) }
    }

    @Test func theStatusTheSwitchTheUsageAndThePaymentPageReadAsTheAppExpects() async throws {
        let all = try Self.answers()
        let app = inference(all.filter { ["inference", "retention", "usage", "checkout"].contains($0.key) })

        let status = try await app.status()
        #expect(status["state"]?.stringValue == "included")
        #expect(status["offer"]?.arrayValue?.first?["id"]?.stringValue == "included:particle-ai/particle-1")
        #expect(status["retention"]?["active"]?.boolValue == false)

        // Turning shared-data mode off: the PUT, then the status read again.
        let after = try await app.set(.revoke)
        #expect(after["state"]?.stringValue == "included")

        let usage = try #require(await app.accountUsage())
        #expect(usage["plan"]?["id"]?.stringValue == "next_pro")
        #expect(usage["packs"]?.arrayValue?.count == 3)

        let page = await app.checkoutURL(pack: "pack_10", returnTo: URL(string: "https://cmux.com/billing")!)
        #expect(page == URL(string: "https://checkout.stripe.com/c/pay/cs_test_1"))
    }

    @Test func aPackNotSoldHereAndASignedOutAccountReadAsNothingOrARefusal() async throws {
        let all = try Self.answers()
        let notSold = inference(all.filter { $0.key == "checkout_not_sold_here" })
        #expect(await notSold.checkoutURL(pack: "pack_10", returnTo: URL(string: "https://cmux.com/billing")!) == nil)

        // The dev Worker's own answer to a request with no live session.
        let signedOut = try #require(all["signed_out"])
        var status = signedOut
        status.path = CloudIncludedInference.statusPath
        let app = inference(["usage": signedOut, "status": status])
        #expect(await app.accountUsage() == nil)
        await #expect(throws: CloudIncludedInference.Refusal(status: 401, code: "not_signed_in",
                                                             message: "the sign-in is missing, expired or revoked; sign in again")) {
            _ = try await app.status()
        }
    }
}
