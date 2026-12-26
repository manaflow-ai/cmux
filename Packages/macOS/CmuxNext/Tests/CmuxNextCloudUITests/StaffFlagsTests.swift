@testable import CmuxNextCloudUI
import Foundation
import Testing

@Suite @MainActor struct StaffFlagsTests {
    private let baseURL = URL(string: "https://api.cmux.com")!

    /// `cmux cloud flags-relay`'s answer line.
    nonisolated private func answer(_ value: String) -> Data { Data(#"{"ok":true,"value":\#(value)}"#.utf8) }
    nonisolated private func refusal(_ status: Int, _ code: String, _ message: String) -> Data {
        Data(#"{"ok":false,"error":{"code":"\#(code)","message":"\#(message)","status":\#(status)}}"#.utf8)
    }
    /// What the app put on the relay's stdin.
    nonisolated private struct Sent: Decodable, Sendable {
        struct Request: Decodable, Sendable { let op: String, overrides: [String: String?]? }
        let api: String, credential: String, team: String?, request: Request
        init(_ stdin: Data) throws { self = try JSONDecoder().decode(Self.self, from: stdin) }
    }

    private let staffPayload = """
    {
      "effective": { "cloud_backend": "v3", "cloud_v3_cow_branch": false },
      "staff_eligible": true,
      "personal_overrides": { "cloud_backend": "v3" },
      "definitions": [
        {
          "key": "cloud_backend",
          "type": "enum",
          "allowedValues": ["v1", "v3"],
          "defaultValue": "v1",
          "description": "Cloud VM backend generation",
          "staffOverridable": true
        },
        {
          "key": "cloud_v3_cow_branch",
          "type": "boolean",
          "defaultValue": false,
          "description": "Enable CoW branching",
          "staffOverridable": true
        }
      ],
      "sources": { "cloud_backend": "personal_override", "cloud_v3_cow_branch": "kill_switch" }
    }
    """

    @Test func staffEligibleShowsSectionAndExposesKillSwitchAndOverrides() async {
        let service = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_staff", team: "team_1") },
            relay: { stdin in
                let sent = try Sent(stdin)
                #expect(sent.request.op == "list")
                #expect(sent.api == "https://api.cmux.com")
                #expect(sent.credential == "tok_staff")
                #expect(sent.team == "team_1")
                return self.answer(self.staffPayload)
            }
        )
        await service.refresh()
        #expect(service.isVisible)
        #expect(service.overrideCount == 1)
        #expect(service.definitions.count == 2)
        #expect(service.effectiveValue(for: "cloud_backend") == .string("v3"))
        #expect(service.personalOverride(for: "cloud_backend") == .string("v3"))
        #expect(service.source(for: "cloud_backend") == "personal_override")
        #expect(service.isKillSwitched("cloud_v3_cow_branch"))
        #expect(!service.isKillSwitched("cloud_backend"))
    }

    @Test func nonStaffAndSignedOutAndErrorsStayCompletelyHidden() async {
        let nonStaff = """
        {
          "effective": { "cloud_backend": "v1" },
          "staff_eligible": false,
          "personal_overrides": { "cloud_backend": "v3" },
          "definitions": [{ "key": "cloud_backend", "type": "enum", "allowedValues": ["v1", "v3"], "defaultValue": "v1" }],
          "sources": { "cloud_backend": "default" }
        }
        """
        let svc1 = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_user", team: nil) },
            relay: { _ in self.answer(nonStaff) }
        )
        await svc1.refresh()
        #expect(!svc1.isVisible)
        #expect(svc1.definitions.isEmpty)
        #expect(svc1.overrideCount == 0)

        let svc2 = StaffFlagsService(
            credentials: { nil },
            relay: { _ in Issue.record("signed-out must not call the relay"); return self.answer(self.staffPayload) }
        )
        await svc2.refresh()
        #expect(!svc2.isVisible)

        let svc3 = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok", team: nil) },
            relay: { _ in self.refusal(503, "flags.unavailable", "retry") }
        )
        await svc3.refresh()
        #expect(!svc3.isVisible)
    }

    @Test func setUnsetResetAndRefusalHandling() async {
        actor Recorder {
            var sent: [Sent.Request] = []
            func record(_ stdin: Data) throws { sent.append(try Sent(stdin).request) }
        }
        let rec = Recorder()
        let clearedPayload = """
        {
          "effective": { "cloud_backend": "v1", "cloud_v3_cow_branch": false },
          "staff_eligible": true,
          "personal_overrides": {},
          "definitions": [{ "key": "cloud_backend", "type": "enum", "allowedValues": ["v1", "v3"], "defaultValue": "v1", "staffOverridable": true }],
          "sources": { "cloud_backend": "default", "cloud_v3_cow_branch": "default" }
        }
        """
        let service = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_staff", team: nil) },
            relay: { stdin in
                try await rec.record(stdin)
                return self.answer(try Sent(stdin).request.op == "reset" ? clearedPayload : self.staffPayload)
            }
        )
        await service.setOverride(key: "cloud_backend", value: .string("v3"))
        await service.setOverride(key: "cloud_backend", value: nil)
        await service.resetAll()
        let sent = await rec.sent
        #expect(sent.map(\.op) == ["set", "set", "reset"])
        #expect(sent[0].overrides == ["cloud_backend": "v3"])
        let cleared: [String: String?] = ["cloud_backend": nil] // the key is sent, with null
        #expect(sent[1].overrides == cleared)
        #expect(sent[2].overrides == nil)
        #expect(service.isVisible)
        #expect(service.overrideCount == 0)

        // 403 staff_required fails closed and clears visibility; clear() resets cleanly.
        let forbidden = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_user", team: nil) },
            relay: { _ in self.refusal(403, "flags.staff_required", "staff only") }
        )
        await forbidden.setOverride(key: "cloud_backend", value: .string("v3"))
        #expect(!forbidden.isVisible)
        #expect(forbidden.errorMessage == "staff only")
        forbidden.clear()
        #expect(forbidden.errorMessage == nil)
    }

    @Test func overlappingRefreshAndSaveNeverLeavesFlagsStuckDisabled() async {
        let gate = AsyncStream.makeStream(of: Void.self)
        let service = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_staff", team: nil) },
            relay: { stdin in
                if try Sent(stdin).request.op == "list" { for await _ in gate.stream { break } }
                return self.answer(self.staffPayload)
            }
        )
        let load = Task { await service.refresh() }
        await Task.yield()
        await service.setOverride(key: "cloud_backend", value: .string("v3"))
        gate.continuation.finish()
        await load.value
        #expect(!service.isLoading)
        #expect(!service.isSaving)
        #expect(service.isVisible)
    }

    /// The origin rules and the token's redaction are the relay's (cmux-tui `cli/staff_flags/relay_tests.rs`); here a
    /// refusal and a relay that does not answer show their own words and send the token nowhere else.
    @Test func aRefusalAndADeadRelayShowTheirWordsAndNeverTheToken() async {
        let refused = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "secret_tok_999", team: nil) },
            relay: { _ in self.refusal(400, "flags.invalid", "origin must be bare https (or loopback http)") }
        )
        await refused.setOverride(key: "cloud_backend", value: .string("v3"))
        #expect(refused.errorMessage == "origin must be bare https (or loopback http)")
        #expect(!refused.isVisible)
        struct NoAnswer: LocalizedError { var errorDescription: String? { "no answer" } }
        let dead = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "secret_tok_999", team: nil) },
            relay: { _ in throw NoAnswer() }
        )
        await dead.setOverride(key: "cloud_backend", value: .string("v3"))
        #expect(dead.errorMessage == "no answer")
        #expect(!dead.isSaving)
    }

    @Test func concurrentRefreshDoesNotPreemptInFlightOverride() async {
        let gate = AsyncStream.makeStream(of: Void.self)
        let service = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_staff", team: nil) },
            relay: { stdin in
                if try Sent(stdin).request.op == "set" { for await _ in gate.stream { break } }
                return self.answer(self.staffPayload)
            }
        )
        let save = Task { await service.setOverride(key: "cloud_backend", value: .string("v3")) }
        await Task.yield()
        await service.refresh() // must not preempt in-flight PATCH
        #expect(service.isSaving)
        gate.continuation.finish()
        await save.value
        #expect(!service.isSaving)
        #expect(!service.isLoading)
        #expect(service.isVisible)
    }

    @Test func visibilityLostCallbackDoesNotFireWhenRefreshStartsToReopen() async {
        let gate = AsyncStream.makeStream(of: Void.self)
        let service = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_staff", team: nil) },
            relay: { _ in
                for await _ in gate.stream { break }
                return self.answer(self.staffPayload)
            }
        )
        let view = StaffFlagsSettingsView(service: service)
        var lostCount = 0
        view.onVisibilityLost = { lostCount += 1 }
        service.clear()
        #expect(lostCount == 1)
        let reloadTask = Task { await service.refresh() }
        await Task.yield()
        // Starting a refresh while snapshot is nil must not fire onVisibilityLost again.
        #expect(lostCount == 1)
        gate.continuation.finish()
        await reloadTask.value
        #expect(service.isVisible)
        #expect(!view.isHidden)
        #expect(lostCount == 1)
    }
}
