@testable import CmuxNextDaemon
import Foundation
import Testing

/// A Cloud API call on the app's own daemon connection (``CloudAPISocketCall``) is the `cmux cloud api` child's call
/// without the child: the same operation and params (`cli/cloud_api.rs` `params`), the same answer line, and the same
/// failure mapping (`from_error`). No child process and no temp file is made per call (fseventsd, 2026-11-30).
struct CloudAPISocketCallTests {
    private static func object(_ json: String) throws -> [String: JSONValue] {
        guard case .object(let value) = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return value
    }

    @Test func theRequestBecomesTheOperationsParamsAsTheCLIBuildsThem() throws {
        let input = Data(#"{"call":"owner.op","api":"https://cmux.example","auth":"owner","credential":"tok","team":"team_a","app_version":"1.0","args":{"route":"read","body_json":"{}"}}"#.utf8)
        let (request, key) = try #require(CloudAPISocketCall.split(input))
        #expect(key.isEmpty)
        let params = CloudAPISocketCall.params(request, key: key)
        #expect(params["machine"] == .string("current"))
        #expect(params["session"] == .string("current"))
        #expect(params["api"] == .string("https://cmux.example"))
        #expect(params["auth"] == .string("owner"))
        #expect(params["access_token"] == .string("tok"))
        #expect(params["team"] == .string("team_a"))
        #expect(params["app_version"] == .string("1.0"))
        #expect(params["local_only"] == .bool(false))
        #expect(params["args"] == .object(["route": .string("read"), "body_json": .string("{}")]))
        #expect(params["refresh_token"] == nil)
        #expect(params["key_base64"] == nil)
    }

    /// `owner.acpmux_keyed_start` sends the person key after the JSON line: it goes as `key_base64`, never in `args`.
    @Test func aKeyedStartsKeyGoesAsBase64() throws {
        var input = Data(#"{"call":"owner.acpmux_keyed_start","api":"a","auth":"owner","credential":"c","args":{"key_length":3}}"#.utf8)
        input.append(0x0A)
        input.append(Data([1, 2, 3]))
        let (request, key) = try #require(CloudAPISocketCall.split(input))
        #expect(key == Data([1, 2, 3]))
        #expect(CloudAPISocketCall.params(request, key: key)["key_base64"] == .string(Data([1, 2, 3]).base64EncodedString()))
    }

    /// The library's own failure when the daemon ran the call; a transport failure with the refusal's message otherwise
    /// (the daemon's `busy` past its 32 workers).
    @Test func aRefusalMapsAsTheCLIMapsIt() throws {
        let http = try Self.object(#"{"extra":{"failure":{"kind":"http","status":404,"code":"nope","message":"m"}}}"#)
        #expect(CloudAPISocketCall.failure(message: "operation failed", details: .object(http))
                    == .object(["kind": .string("http"), "status": .number(404), "code": .string("nope"), "message": .string("m")]))
        #expect(CloudAPISocketCall.failure(message: "busy", details: .object(["limit": .number(32)]))
                    == .object(["kind": .string("transport"), "message": .string("busy")]))
    }

    /// Every `cloud.*` read of resource-operations-v2.json is in ``CloudAPISocketCall/reads`` and no mutation is: a read
    /// sent as a mutation (or one sent without its key) is refused by the daemon.
    @Test func theReadsMatchTheOperationsSpec() throws {
        let spec = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("cmux-tui/spec/resource-operations-v2.json")
        guard let data = try? Data(contentsOf: spec) else { return }  // a sparse checkout without cmux-tui
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let operations = try #require(root["operations"] as? [String: Any])
        var reads: Set<String> = []
        for (name, value) in operations where name.hasPrefix("cloud.") {
            if (value as? [String: Any])?["class"] as? String == "read" { reads.insert(String(name.dropFirst("cloud.".count))) }
        }
        #expect(!reads.isEmpty)
        #expect(reads == CloudAPISocketCall.reads)
    }

    @Test func noConnectionLinkIsEmptyUntilSet() {
        let link = CloudAPIDaemonLink()
        #expect(link.connection == nil)
    }
}

/// The same call on a real daemon: `cloud.vm.domains` against an API that cannot be reached answers the child's own
/// transport failure line, and no `cmux cloud api` child starts for it.
@Suite(.enabled(if: RealBinary.isBranchBuild, "needs the same-tree cmux-tui (scripts/cmux-next/pin-cmux-tui.sh fetch)"),
       .timeLimit(.minutes(2)), .liveDaemon)
struct CloudAPISocketCallLiveTests {
    @Test func aCallOnTheDaemonConnectionAnswersAsTheChildDid() async throws {
        let harness = try await BranchDaemonHarness.start()
        do {
            let input = Data(#"{"call":"vm.domains","api":"https://cmux.invalid","auth":"owner","credential":"x","args":{}}"#.utf8)
            let outcome = try await CloudAPISocketCall.send(input, on: harness.connection, timeout: .seconds(30))
            guard case .answer(let line) = outcome else {
                Issue.record("expected an answer line, got \(outcome)")
                await harness.stop()
                return
            }
            let answer = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            #expect(answer["ok"] as? Bool == false)
            let error = try #require(answer["error"] as? [String: Any])
            #expect(error["kind"] as? String == "transport", "answer: \(String(decoding: line, as: UTF8.self))")
        } catch {
            await harness.stop()
            throw error
        }
        await harness.stop()
    }
}
