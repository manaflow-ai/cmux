public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// Settings > Chief > Phone Number: the Chief's own phone number on the mobile service
/// (`/v1/me/chief-phone*`, cmux-next-ios PROTOCOL.md "Chief phone", plans/cmux-next/chief-phone-call-DESIGN.md
/// 3.1 and 5). The service owns the number, the owner check, voicemail and the recent calls; this type only
/// relays the signed-in person's requests and answers the service's state as it is
/// (webviews/src/pages/settings/ops.ts `ChiefPhoneState`).
///
/// Not a `SettingDescriptor` (plans/cmux-next/settings-surfaces.md, Agent checklist, exempt with this reason):
/// the number is account state on the server, billed and tied to the person's phone, so it is no cmux.json key
/// and has no palette, `cmux settings` or MCP surface. Every change (`run`) needs the person's own click in the
/// Settings page (`PageCallContext.userGesture`) or a native confirmation; an agent's or a script's call is
/// refused, as a security-class setting is.
@MainActor
public final class SettingsChiefPhone: PageProvider {
    public static let stateOp = "cmux.settings.chiefPhone.state"
    public static let runOp = "cmux.settings.chiefPhone.run"

    /// One request to the mobile service as the signed-in person: method, path (`/v1/me/chief-phone`), JSON body.
    /// Answers the body and the HTTP status; nil when no one is signed in (or this build reaches no mobile service).
    public typealias Send = @MainActor (_ method: String, _ path: String, _ body: Data?) async throws -> (Data, Int)?

    private let send: Send

    public init(send: @escaping Send) {
        self.send = send
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case Self.stateOp: return try await state()
        case Self.runOp: return try await run(params, context: context)
        default: throw PageError.unknownOp(op)
        }
    }

    /// `GET /v1/me/chief-phone`, as the service answers it.
    func state() async throws -> JSONValue {
        let (body, status) = try await request("GET", "/v1/me/chief-phone", nil)
        guard status == 200, let value = try? JSONValue.parse(body), value.objectValue != nil else {
            throw Self.refusal(body, status: status)
        }
        return value
    }

    /// One gesture: `provision` (optional `area_code`), `release`, `pause`, `resume`, `verifyOwner` with the
    /// owner's `number`, `removeOwner`. Answers `{ok, state, error}`: the state after the gesture (null when
    /// it could not be read) and the service's refusal in its words.
    func run(_ params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        let action = params["action"]?.stringValue ?? ""
        guard context.userGesture || context.isConfirmedUser else {
            throw PageError(code: PageNativeOp.userOnlyCode, message: "\(action) needs a click in Settings")
        }
        let (method, path, body) = try Self.route(action: action, params: params)
        let (reply, status) = try await request(method, path, body)
        let error: JSONValue
        if (200..<300).contains(status) {
            error = .null
        } else {
            let refusal = Self.refusal(reply, status: status)
            if refusal.code == Self.signedOutCode { throw refusal }
            error = ["code": .string(refusal.code), "message": .string(refusal.message)]
        }
        // Every answer but `verifyOwner`'s is the state already; read it after that one, and after a refusal.
        let answered = (try? JSONValue.parse(reply)).flatMap { $0["state"] != nil ? $0 : nil }
        var state: JSONValue? = error == .null ? answered : nil
        if state == nil { state = try? await self.state() }
        return ["ok": .bool(error == .null), "state": state ?? .null, "error": error]
    }

    /// The service request for a gesture; throws `invalidParams` for an unknown action or a missing number.
    nonisolated static func route(action: String, params: JSONValue) throws -> (String, String, Data?) {
        switch action {
        case "provision":
            var fields: [String: JSONValue] = [:]
            if let area = params["area_code"]?.stringValue?.trimmingCharacters(in: .whitespaces), !area.isEmpty {
                guard area.count == 3, area.allSatisfy(\.isASCII), area.allSatisfy(\.isNumber) else {
                    throw PageError.invalidParams("area_code is three digits")
                }
                fields["area_code"] = .string(area)
            }
            return ("POST", "/v1/me/chief-phone/number", try encode(.object(fields)))
        case "release":
            return ("DELETE", "/v1/me/chief-phone/number", nil)
        case "pause", "resume":
            return ("PUT", "/v1/me/chief-phone", try encode(["enabled": .bool(action == "resume")]))
        case "verifyOwner":
            let number = params["number"]?.stringValue?.filter { !" ()-.".contains($0) } ?? ""
            guard number.hasPrefix("+"), (8...16).contains(number.count), number.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) else {
                throw PageError.invalidParams("number is a phone number in international format, like +14155550123")
            }
            return ("POST", "/v1/me/chief-phone/owner", try encode(["number": .string(number)]))
        case "removeOwner":
            return ("DELETE", "/v1/me/chief-phone/owner", nil)
        default:
            throw PageError.invalidParams("unknown action \(action)")
        }
    }

    /// The refusal code for no signed-in person (the page shows "Sign in" and no Retry).
    nonisolated static let signedOutCode = "chief_phone.signed_out"

    /// The service's `{error: {code, message}}`, or a code for the status when the body has none.
    nonisolated static func refusal(_ body: Data, status: Int) -> PageError {
        if status == 401 { return PageError(code: signedOutCode, message: "sign in to cmux") }
        let error = (try? JSONValue.parse(body))?["error"]
        let code = error?["code"]?.stringValue ?? (status == 0 ? "chief_phone.unreachable" : "chief_phone.http_\(status)")
        return PageError(code: code, message: error?["message"]?.stringValue ?? "", retryable: status == 0 || status >= 500)
    }

    private func request(_ method: String, _ path: String, _ body: Data?) async throws -> (Data, Int) {
        let answer: (Data, Int)?
        do {
            answer = try await send(method, path, body)
        } catch {
            throw PageError(code: "chief_phone.unreachable", message: "the mobile service did not answer", retryable: true)
        }
        guard let answer else { throw PageError(code: Self.signedOutCode, message: "sign in to cmux") }
        return answer
    }

    nonisolated private static func encode(_ value: JSONValue) throws -> Data {
        try JSONEncoder().encode(value)
    }
}
