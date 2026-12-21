@testable import CmuxNextCloudUI
import Foundation
import Testing

@Suite @MainActor struct StaffFlagsTests {
    private let baseURL = URL(string: "https://api.cmux.com")!

    nonisolated private func response(_ status: Int, _ json: String) -> (Data, HTTPURLResponse) {
        let http = HTTPURLResponse(url: baseURL.appending(path: "v1/me/flags"), statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(json.utf8), http)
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
            transport: { req in
                #expect(req.httpMethod == "GET")
                #expect(req.url?.path() == "/v1/me/flags")
                #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok_staff")
                #expect(req.value(forHTTPHeaderField: "x-cmux-team") == "team_1")
                return self.response(200, self.staffPayload)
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
            transport: { _ in self.response(200, nonStaff) }
        )
        await svc1.refresh()
        #expect(!svc1.isVisible)
        #expect(svc1.definitions.isEmpty)
        #expect(svc1.overrideCount == 0)

        let svc2 = StaffFlagsService(
            credentials: { nil },
            transport: { _ in Issue.record("signed-out must not send HTTP"); return self.response(200, "{}") }
        )
        await svc2.refresh()
        #expect(!svc2.isVisible)

        let svc3 = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok", team: nil) },
            transport: { _ in self.response(503, #"{"code":"flags.unavailable","message":"retry"}"#) }
        )
        await svc3.refresh()
        #expect(!svc3.isVisible)
    }

    @Test func setUnsetResetAndRefusalHandling() async {
        actor Recorder {
            var methods: [String] = []
            var bodies: [String] = []
            func record(_ req: URLRequest) {
                methods.append(req.httpMethod ?? "")
                bodies.append(req.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "")
            }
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
            transport: { req in
                await rec.record(req)
                switch req.httpMethod {
                case "PATCH": return self.response(200, self.staffPayload)
                case "DELETE": return self.response(200, clearedPayload)
                default: return self.response(200, self.staffPayload)
                }
            }
        )
        await service.setOverride(key: "cloud_backend", value: .string("v3"))
        await service.setOverride(key: "cloud_backend", value: nil)
        await service.resetAll()
        let methods = await rec.methods
        let bodies = await rec.bodies
        #expect(methods == ["PATCH", "PATCH", "DELETE"])
        #expect(bodies[0].contains(#""cloud_backend":"v3""#))
        #expect(bodies[1].contains(#""cloud_backend":null"#))
        #expect(service.isVisible)
        #expect(service.overrideCount == 0)

        // 403 staff_required fails closed and clears visibility; clear() resets cleanly.
        let forbidden = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_user", team: nil) },
            transport: { _ in self.response(403, #"{"code":"flags.staff_required","message":"staff only"}"#) }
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
            transport: { req in
                if req.httpMethod == "GET" { for await _ in gate.stream { break } }
                return self.response(200, self.staffPayload)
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

    @Test func rejectsUnsafeOriginsBeforeSendingBearerAndRedactsTokenFromErrors() async {
        for bad in ["http://example.com", "https://api.cmux.com/prefix", "https://user:pw@api.cmux.com", "https://api.cmux.com?a=1"] {
            let svc = StaffFlagsService(
                credentials: { .init(baseURL: URL(string: bad)!, bearer: "secret_tok_999", team: nil) },
                transport: { _ in Issue.record("unsafe origin must not invoke transport"); return self.response(200, "{}") }
            )
            await svc.setOverride(key: "cloud_backend", value: .string("v3"))
            #expect(!svc.isVisible)
        }
        let redacted = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "secret_tok_999", team: nil) },
            transport: { _ in self.response(400, #"{"code":"flags.invalid","message":"bad token secret_tok_999"}"#) }
        )
        await redacted.setOverride(key: "cloud_backend", value: .string("v3"))
        #expect(redacted.errorMessage?.contains("secret_tok_999") == false)
        #expect(redacted.errorMessage?.contains("[redacted]") == true)
    }

    @Test func concurrentRefreshDoesNotPreemptInFlightOverride() async {
        let gate = AsyncStream.makeStream(of: Void.self)
        let service = StaffFlagsService(
            credentials: { .init(baseURL: self.baseURL, bearer: "tok_staff", team: nil) },
            transport: { req in
                if req.httpMethod == "PATCH" { for await _ in gate.stream { break } }
                return self.response(200, self.staffPayload)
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
            transport: { _ in
                for await _ in gate.stream { break }
                return self.response(200, self.staffPayload)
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
