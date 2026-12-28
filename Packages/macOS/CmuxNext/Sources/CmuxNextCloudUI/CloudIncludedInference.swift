public import CmuxNextPageContract
public import Foundation
import CmuxNextCompat

/// What the app asks the Cloud control plane about the plan's included models, for Settings > Cloud > Included models
/// and Settings > Accounts > Billing: the inference status, the data tier's switch, the account's usage and a credit
/// pack's payment page. Each answer is the backend's JSON passed through (`CloudAccountAPI` sends the calls); the only
/// thing decided here is which request a page's word becomes.
public nonisolated struct CloudIncludedInference: Sendable {
    /// One call to the control plane: method, path and JSON body in, HTTP status and body out.
    public typealias Call = @Sendable (_ method: String, _ path: String, _ body: Data?) async throws -> (status: Int, body: Data)

    /// A change the page's switch asks for (`cmux.settings.cloud.inference.set`'s `change`).
    public nonisolated enum Change: String, Sendable, CaseIterable {
        /// The person agrees to shared-data mode.
        case agree
        /// A team admin agrees for themselves and enables the team in the same request.
        case agreeTeam = "agree:team"
        /// The person goes back to zero data retention.
        case revoke
        /// A team admin allows shared-data mode for the team.
        case teamOn = "team:on"
        /// A team admin forbids it.
        case teamOff = "team:off"

        /// Whether the change widens what leaves the person's hands (prompts may be kept by a provider): only the
        /// person's own press may ask for it. The other two only narrow.
        public var widens: Bool { self == .agree || self == .agreeTeam || self == .teamOn }

        /// `PUT /v1/model-route/retention`'s body (cloud-ts protocol `InferenceRetentionChange`).
        public var body: JSONValue {
            switch self {
            case .agree: ["consent": true]
            case .agreeTeam: ["consent": true, "team_enabled": true]
            case .revoke: ["consent": false]
            case .teamOn: ["team_enabled": true]
            case .teamOff: ["team_enabled": false]
            }
        }
    }

    /// Why a call gave no answer: the HTTP status and the backend's own words, when it said any.
    public nonisolated struct Refusal: Error, Sendable, Hashable {
        /// The HTTP status.
        public var status: Int
        /// The backend's error code, when it named one.
        public var code: String?
        /// The backend's words, when it said any.
        public var message: String?

        /// A refusal with `status` and the backend's code and words.
        public init(status: Int, code: String? = nil, message: String? = nil) {
            self.status = status
            self.code = code
            self.message = message
        }
    }

    /// The inference status' route.
    public static let statusPath = "v1/model-route/inference"
    /// The data tier's switch.
    public static let retentionPath = "v1/model-route/retention"
    /// The billing area's usage.
    public static let usagePath = "v1/account/usage"
    /// A credit pack's payment page.
    public static let checkoutPath = "v1/model-route/credits/checkout"

    private let call: Call
    private let verify: @Sendable () async -> Void

    /// The control plane's calls as the signed-in person, on a host without device verification.
    public init(call: @escaping Call) {
        self.init(verify: {}, call: call)
    }

    /// - Parameters:
    ///   - verify: Recheck free eligibility on this Mac when a successful agreement requires device verification.
    ///   - call: The control plane's calls as the signed-in person.
    public init(verify: @escaping @Sendable () async -> Void, call: @escaping Call) {
        self.verify = verify
        self.call = call
    }

    /// `GET /v1/model-route/inference`: the backend's `InferenceStatus`, as it is.
    @concurrent public func status() async throws -> JSONValue {
        try await Self.object(call("GET", Self.statusPath, nil))
    }

    /// Sends `change`, then answers the status after it. A refused change throws and nothing is read.
    @concurrent public func set(_ change: Change) async throws -> JSONValue {
        let saved = try await Self.object(call("PUT", Self.retentionPath, JSONCoders.encode(change.body)))
        if change == .agree || change == .agreeTeam, saved["active"]?.boolValue == true,
           saved["hardware_attestation_required"]?.boolValue == true {
            await verify()
        }
        return try await status()
    }

    /// `GET /v1/account/usage`: the backend's `AccountUsage`, as it is; nil when it could not be read (signed out,
    /// a backend without the route, any failure), so the billing card draws without it.
    public func accountUsage() async -> JSONValue? { await fetchAccountUsage() }

    // Keep the public forwarder non-`@concurrent` so MainActor lazy initializers can call it without
    // tripping default-argument isolation checks. The network operation itself remains concurrent.
    @concurrent private func fetchAccountUsage() async -> JSONValue? {
        guard let usage = try? await Self.object(call("GET", Self.usagePath, nil)), usage["state"]?.stringValue != "unavailable" else { return nil }
        return usage
    }

    /// The payment page of `pack` (`POST /v1/model-route/credits/checkout`), returning to `returnTo` when paid or
    /// cancelled; nil when the backend sells none here ("purchases are not available here"), answered anything but an
    /// https address, or could not be asked. The caller then opens the billing page instead.
    @concurrent public func checkoutURL(pack: String, returnTo: URL) async -> URL? {
        let kind = pack.hasPrefix("pack_minutes_") ? "machine_minutes" : "inference"
        let body: JSONValue = ["kind": .string(kind), "pack": .string(pack), "success_url": .string(returnTo.absoluteString),
                               "cancel_url": .string(returnTo.absoluteString)]
        guard let data = try? JSONCoders.encode(body), let answer = try? await Self.object(call("POST", Self.checkoutPath, data)),
              let raw = answer["url"]?.stringValue, let url = URL(string: raw), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    /// A 2xx JSON object, else the backend's refusal (`{error: "words", code?}` or `{error: {code, message}}`).
    static func object(_ reply: (status: Int, body: Data)) throws -> JSONValue {
        let parsed = try? JSONValue.parse(reply.body)
        guard (200..<300).contains(reply.status), let parsed, parsed.objectValue != nil else {
            let error = parsed?["error"]
            throw Refusal(status: reply.status, code: parsed?["code"]?.stringValue ?? error?["code"]?.stringValue,
                          message: error?.stringValue ?? error?["message"]?.stringValue)
        }
        return parsed
    }
}
