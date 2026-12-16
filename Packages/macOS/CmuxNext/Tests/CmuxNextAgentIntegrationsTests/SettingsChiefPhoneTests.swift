@testable import CmuxNextAgentIntegrations
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

@MainActor struct SettingsChiefPhoneTests {
    nonisolated static let click = PageCallContext(page: "cmux.settings", userGesture: true, gestureEvent: 1)
    nonisolated static let script = PageCallContext(page: "cmux.settings")
    static let view = #"{"configured":true,"provider":"sim","state":"active","number":"+14155550100","owner":null,"verify":null,"mac":{"online":true,"reason":null},"voicemail":{"waiting":0},"recent":[]}"#

    final class Recorder {
        var requests: [(String, String, String?)] = []
        var replies: [(String, Int)] = []
    }

    private func page(_ recorder: Recorder, signedIn: Bool = true) -> SettingsChiefPhone {
        SettingsChiefPhone { method, path, body in
            guard signedIn else { return nil }
            recorder.requests.append((method, path, body.flatMap { String(data: $0, encoding: .utf8) }))
            let reply = recorder.replies.isEmpty ? (Self.view, 200) : recorder.replies.removeFirst()
            return (Data(reply.0.utf8), reply.1)
        }
    }

    @Test func aGestureWithoutTheClickIsRefusedAndSendsNothing() async {
        let recorder = Recorder()
        await #expect(throws: PageError.self) {
            _ = try await page(recorder).call(SettingsChiefPhone.runOp, params: ["action": "provision"], context: Self.script)
        }
        #expect(recorder.requests.isEmpty)
    }

    @Test func readPassesTheServiceStateThrough() async throws {
        let recorder = Recorder()
        let state = try await page(recorder).call(SettingsChiefPhone.stateOp, params: [:], context: Self.script)
        #expect(state["number"]?.stringValue == "+14155550100")
        #expect(recorder.requests.map(\.1) == ["/v1/me/chief-phone"])
    }

    @Test func signedOutIsItsOwnRefusal() async {
        let recorder = Recorder()
        do {
            _ = try await page(recorder, signedIn: false).call(SettingsChiefPhone.stateOp, params: [:], context: Self.script)
            Issue.record("expected a refusal")
        } catch let error as PageError {
            #expect(error.code == SettingsChiefPhone.signedOutCode)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func eachActionMapsToItsRoute() throws {
        let cases: [(JSONValue, String, String)] = [
            (["action": "provision"], "POST", "/v1/me/chief-phone/number"),
            (["action": "release"], "DELETE", "/v1/me/chief-phone/number"),
            (["action": "pause"], "PUT", "/v1/me/chief-phone"),
            (["action": "resume"], "PUT", "/v1/me/chief-phone"),
            (["action": "verifyOwner", "number": "+1 (415) 555-0123"], "POST", "/v1/me/chief-phone/owner"),
            (["action": "removeOwner"], "DELETE", "/v1/me/chief-phone/owner"),
        ]
        for (params, method, path) in cases {
            let route = try SettingsChiefPhone.route(action: params["action"]?.stringValue ?? "", params: params)
            #expect(route.0 == method)
            #expect(route.1 == path)
        }
        let pause = try SettingsChiefPhone.route(action: "pause", params: ["action": "pause"])
        #expect(String(data: pause.2 ?? Data(), encoding: .utf8) == #"{"enabled":false}"#)
        let verify = try SettingsChiefPhone.route(action: "verifyOwner", params: ["number": "+1 (415) 555-0123"])
        #expect(String(data: verify.2 ?? Data(), encoding: .utf8) == #"{"number":"+14155550123"}"#)
        #expect(throws: PageError.self) { _ = try SettingsChiefPhone.route(action: "verifyOwner", params: ["number": "4155550123"]) }
        #expect(throws: PageError.self) { _ = try SettingsChiefPhone.route(action: "provision", params: ["area_code": "41"]) }
        #expect(throws: PageError.self) { _ = try SettingsChiefPhone.route(action: "dial", params: [:]) }
    }

    @Test func verifyReadsTheStateAfterTheCode() async throws {
        let recorder = Recorder()
        recorder.replies = [(#"{"verify":{"code":"123456","expires_at":"2026-12-15T10:10:00.000Z"}}"#, 200)]
        let answer = try await page(recorder).call(SettingsChiefPhone.runOp, params: ["action": "verifyOwner", "number": "+14155550123"], context: Self.click)
        #expect(answer["ok"]?.boolValue == true)
        #expect(answer["state"]?["number"]?.stringValue == "+14155550100")
        #expect(recorder.requests.map(\.1) == ["/v1/me/chief-phone/owner", "/v1/me/chief-phone"])
    }

    @Test func aRefusalKeepsTheServiceWords() async throws {
        let recorder = Recorder()
        recorder.replies = [(#"{"error":{"code":"rate_limited","message":"too many numbers today"}}"#, 429)]
        let answer = try await page(recorder).call(SettingsChiefPhone.runOp, params: ["action": "provision"], context: Self.click)
        #expect(answer["ok"]?.boolValue == false)
        #expect(answer["error"]?["code"]?.stringValue == "rate_limited")
        #expect(answer["state"]?["state"]?.stringValue == "active")
    }
}
