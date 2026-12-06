#if DEBUG
import Foundation

/// The Cloud service as the in-action states report fakes it (`CMUX_MOBILE_FAULTS=cloud.service=mock`):
/// ``ChiefCloudHTTP`` answers from here instead of the network, in the service's own reply shapes, so
/// ``ChiefSources`` reads, refusals and waits go through their real paths. Nothing else changes.
/// - `cloud.chiefs=none|one`: `chief.list` has no Cloud Chief, or one (Atlas, its brain on);
/// - `cloud.brains=403|404`: the brain probe (403: Chief brains run here, offer Create; 404: not here);
/// - `cloud.chief.create=hang|fail`: `chief.create` never answers, or is refused.
enum MockCloudService {
    static var isOn: Bool { MockFaults.mode("cloud.service") == "mock" }

    static var chief: [String: Any] { [
        "id": "agent_mock_atlas", "display_name": "Atlas", "is_default": true,
        "main_conversation": "conv_mock_atlas", "rev": 1,
    ] }

    static func reply(_ method: String, _ path: String, body: Data?) async throws -> ChiefCloudHTTP.Reply? {
        guard isOn else { return nil }
        try await Task.sleep(for: .milliseconds(250))
        let object = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let op = object["op"] as? String
        func ok(_ value: Any) -> ChiefCloudHTTP.Reply {
            ChiefCloudHTTP.Reply(status: 200, body: (try? JSONSerialization.data(withJSONObject: ["value": value])) ?? Data())
        }
        func refused(_ status: Int, _ code: String, _ message: String) -> ChiefCloudHTTP.Reply {
            let body = ["error": ["code": code, "message": message]]
            return ChiefCloudHTTP.Reply(status: status, body: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
        }
        switch (method, op) {
        case ("POST", "chief.list"?):
            return ok(["chiefs": MockFaults.mode("cloud.chiefs") == "one" ? [chief] : []])
        case ("POST", "team.hosts.list"?):
            return ok(["hosts": [Any]()])
        case ("POST", "chief.create"?):
            switch MockFaults.mode("cloud.chief.create") {
            case "hang"?:
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
                throw CancellationError()
            case "fail"?:
                return refused(403, "chief.limit", "You can't make another Chief on this plan.")
            default:
                return ok(["id": "agent_mock_new", "display_name": "Chief", "main_conversation": "conv_mock_new", "rev": 1])
            }
        case ("GET", _) where path.hasSuffix("/brain"):
            if path.contains(ChiefSources.probeAgent) {
                let status = Int(MockFaults.mode("cloud.brains") ?? "") ?? 403
                return refused(status, status == 404 ? "not_found" : "forbidden", "")
            }
            return ok(["config": ["enabled": true]])
        default:
            return ok([String: Any]())
        }
    }
}
#endif
