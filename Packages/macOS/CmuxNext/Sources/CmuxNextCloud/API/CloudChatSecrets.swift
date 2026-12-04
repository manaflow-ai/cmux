public import Foundation

/// A Cloud chat's secret variables, kept off its machine (cmux-platform `POST /v1/machines/{id}/chat-secrets`,
/// vault/ChatSecrets.ts): each value goes into the vault pinned to its hosts, and the machine's network adds it to
/// requests toward them. The machine gets a placeholder (`cmux-secret://NAME`), never the value. Sent by the
/// cmux-cloud-api crate (`machine.chat_secrets`) on this Mac's daemon, the values in the request's raw tail: never in
/// argv, a JSON value of the request, a log or an answer.
public nonisolated struct CloudChatSecrets {
    public nonisolated init() {}
    /// One secret: its name, value and, when not the name's known ones, the hosts it is sent to.
    public struct Secret: Sendable, Equatable {
        public var name: String
        public var value: String
        public var hosts: [String]
        public init(name: String, value: String, hosts: [String] = []) {
            self.name = name
            self.value = value
            self.hosts = hosts
        }
    }

    /// What the platform did: each name's placeholder (what the agent gets) and the hosts it goes to, or why not.
    public enum Outcome: Sendable, Equatable {
        case granted(env: [String: String], routes: [String: [String]])
        /// `code` is the platform's (`vault.chat_secrets_off`, `vault.secret_without_host`, ...) or the call's failure
        /// kind (`not_signed_in`, `transport`, `timed_out`, ...); `message` never holds a value.
        case refused(code: String, message: String)
    }

    /// The platform's code when this deployment can't keep a chat's secrets off its machine yet.
    public static let unavailableCode = "vault.chat_secrets_off"

    /// The request's tail: the platform's body, `{"secrets": [{name, value, hosts?}]}`.
    static func body(_ secrets: [Secret]) -> Data? {
        let entries: [[String: Any]] = secrets.map { secret in
            var entry: [String: Any] = ["name": secret.name, "value": secret.value]
            if !secret.hosts.isEmpty { entry["hosts"] = secret.hosts }
            return entry
        }
        return try? JSONSerialization.data(withJSONObject: ["secrets": entries], options: [.sortedKeys])
    }

    /// The outcome of one `cmux cloud api` answer line.
    static func outcome(_ line: Data) -> Outcome {
        struct Answer: Decodable {
            struct Body: Decodable { var env: [String: String]; var routes: [String: [String]]? }
            struct Failure: Decodable { var kind: String?; var code: String?; var message: String? }
            var ok: Bool
            var body: Body?
            var error: Failure?
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: line) else { return .refused(code: "transport", message: "") }
        if answer.ok, let body = answer.body { return .granted(env: body.env, routes: body.routes ?? [:]) }
        return .refused(code: answer.error?.code ?? answer.error?.kind ?? "transport", message: answer.error?.message ?? "")
    }
}

extension CloudCLICall {
    /// Sets machine `machine`'s chat secrets to `secrets` (the whole set; empty revokes them all), as the signed-in
    /// person of `auth`, through this Mac's daemon at `socket`.
    @MainActor
    public func chatSecrets(machine: String, secrets: [CloudChatSecrets.Secret], signedIn auth: CloudAuth, socket: String?) async -> CloudChatSecrets.Outcome {
        guard let socket else { return .refused(code: "transport", message: "") }
        let body = await Task.detached(priority: .userInitiated) { CloudChatSecrets.body(secrets) }.value
        guard let body else { return .refused(code: "transport", message: "") }
        let line = await cloudAPI("machine.chat_secrets", args: ["machine": machine, "body_length": body.count], signedIn: auth,
                                  socket: socket, timeout: .seconds(75), tail: body)
        return await Task.detached(priority: .userInitiated) { CloudChatSecrets.outcome(line) }.value
    }
}
