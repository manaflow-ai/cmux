#if DEBUG
import CmuxMobileTransport
import Foundation

/// The mock Chief's control channel (`chief.engine.get`, `chief.engine.set`, `chief.stop`) for the
/// in-action states report: a ``MockMacLink`` that answers as the Mac's Chief owner does, so Chief's
/// settings and the composer's `/` list read a real ``ChiefControl``. Only with a `chief.engine` fault:
/// - `chief.engine=ok`: the engine report, with no skills (`/` asks the Mac);
/// - `chief.engine=hang`: no answer (the read waits out ``ChiefControl/replyDeadline``);
/// - `chief.engine=busy`: the Mac's "Chief is busy" refusal (os error 35), so the page retries.
/// `chief.engineSet=fail`: a change is refused (`internal`).
enum ChiefMockControl {
    static var faulted: Bool { MockFaults.mode("chief.engine") != nil }

    static func make() -> ChiefControl? {
        guard faulted else { return nil }
        let link = MockMacLink { _, request in respond(request) }
        return ChiefControl(client: DaemonClient(channel: link.channelNow(service: "chief")))
    }

    static var report: [String: Any] { [
        "engine": ["harness": "claude", "model": "opus", "effort": "high"],
        "choice": ["harness": "claude", "model": "opus", "effort": "high"],
        "recent": [] as [Any],
        "offered": ["models": [["id": "opus", "name": "Opus"], ["id": "sonnet", "name": "Sonnet"]], "efforts": ["low", "high"]],
    ] }

    static func respond(_ request: Data) -> [Data] {
        let trimmed = request.last == 0x0A ? request.dropLast() : request
        guard let object = try? JSONSerialization.jsonObject(with: trimmed) as? [String: Any],
              let id = object["id"] as? String, let operation = object["operation"] as? String else { return [] }
        func line(ok: Bool, _ body: [String: Any]) -> [Data] {
            var reply: [String: Any] = ["protocol": "cmux.protocol/2", "type": "response", "id": id, "ok": ok]
            reply[ok ? "result" : "error"] = body
            guard var data = try? JSONSerialization.data(withJSONObject: reply) else { return [] }
            data.append(0x0A)
            return [data]
        }
        switch operation {
        case "chief.engine.get":
            switch MockFaults.mode("chief.engine") {
            case "hang"?: return []
            case "busy"?:
                return line(ok: false, ["code": "operation.failed", "message": "unavailable",
                                        "details": ["operation": "chief.engine.get", "reason": "unavailable",
                                                    "extra": ["message": "Resource temporarily unavailable (os error 35)"]]])
            default: return line(ok: true, report)
            }
        case "chief.engine.set":
            if MockFaults.mode("chief.engineSet") == "fail" {
                return line(ok: false, ["code": "internal", "message": "the engine file could not be written"])
            }
            return line(ok: true, ["value": report])
        case "chief.stop":
            return line(ok: true, ["value": ["stopped": true]])
        default:
            return line(ok: false, ["code": "unknown_operation", "message": operation])
        }
    }
}
#endif
