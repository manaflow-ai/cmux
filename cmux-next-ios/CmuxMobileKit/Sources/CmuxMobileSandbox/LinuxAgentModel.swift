import Foundation

/// The on-device agent's model: cmux Cloud's model router (`POST /v1/inference/v1/messages`, the Messages
/// API with client tools), called as the signed-in account with its own access token. No provider key is on
/// the phone; the router meters the account (a paid plan or cmux credits) like any other cmux AI use.
public struct LinuxAgentModel: Sendable {
    /// The Cloud API origin (`CmuxMobileCloudAPIBase`, or a DEV build's override); nil: none in this build.
    public var baseURL: URL?
    /// The account's access token; `true` asks for a new one after a 401.
    public var accessToken: @Sendable (_ forceRefresh: Bool) async throws -> String
    /// Teams to act in, in order (`x-cmux-team`; nil: the personal team). The next one is tried when the
    /// router refuses a team (not on this deployment, no plan or credits).
    public var teams: [String?]
    /// Adds the build's headers (its cloud data space) to each request.
    public var prepare: @Sendable (inout URLRequest) throws -> Void
    /// Models to use, in order: the next one is tried when the router does not serve one.
    public var models: [String]
    public var session: URLSession

    /// What `x-cmux-team` takes: a cmux team id (`team_` and 20 hex digits) or a Stack team's UUID. Other
    /// ids the app holds (its own placeholders) are never sent.
    public static func isTeamID(_ id: String) -> Bool {
        id.wholeMatch(of: /team_[0-9a-f]{20}/) != nil || UUID(uuidString: id) != nil
    }

    public static let defaultModels = ["deepseek/deepseek-v4-flash", "deepseek/deepseek-v4.1-flash", "google/gemini-4-neon"]

    public init(baseURL: URL?, accessToken: @escaping @Sendable (Bool) async throws -> String, teams: [String?] = [nil],
                prepare: @escaping @Sendable (inout URLRequest) throws -> Void = { _ in },
                models: [String] = Self.defaultModels, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.accessToken = accessToken
        let usable = teams.filter { $0.map(Self.isTeamID) ?? true }
        self.teams = usable.isEmpty ? [nil] : usable
        self.prepare = prepare
        self.models = models.isEmpty ? Self.defaultModels : models
        self.session = session
    }

    /// A refusal or failure, in words for the person.
    public struct Failure: Error, Equatable, Sendable {
        public var message: String
        public init(_ message: String) { self.message = message }
    }

    /// One request: `body` is the Messages request without `model` (added here). Returns the reply's JSON and
    /// the model that answered. Tries each team and model the router refuses, keeping the first that works.
    public func send(_ body: [String: JSONValueLite], preferred: Preferred) async throws -> (reply: Data, used: Preferred) {
        guard let baseURL else { throw Failure(String(localized: "This build has no cmux Cloud address, so the agent can't reach a model.")) }
        let url = baseURL.appendingPathComponent("v1/inference/v1/messages")
        var last = Failure(String(localized: "The model router refused every model."))
        // The first refusal says the most (the personal team's own answer): later teams' refusals don't replace it.
        var firstRefusal: Failure?
        let teams = Self.ordered(teams, first: preferred.team)
        let models = Self.ordered(models, first: preferred.model)
        for team in teams {
            for model in models {
                var payload = body
                payload["model"] = .string(model)
                let data = try JSONValueLite.object(payload).encoded()
                let (status, reply) = try await post(url, data, team: team)
                if (200..<300).contains(status) { return (reply, Preferred(team: team, model: model)) }
                let error = Self.routerError(reply)
                last = Self.failure(status: status, code: error.code, message: error.message)
                if status == 402 || status == 403, firstRefusal == nil { firstRefusal = last }
                // A model this deployment does not serve: the next model. A refused team: the next team.
                if status == 400 || status == 404, error.code?.contains("model") == true || error.message.lowercased().contains("model") { continue }
                if status == 402 || status == 403 { break }
                throw last
            }
        }
        throw firstRefusal ?? last
    }

    /// The team and model that answered last: tried first next time.
    public struct Preferred: Equatable, Sendable {
        public var team: String??
        public var model: String?
        public init(team: String?? = nil, model: String? = nil) {
            self.team = team
            self.model = model
        }
    }

    private func post(_ url: URL, _ body: Data, team: String?) async throws -> (Int, Data) {
        var refreshed = false
        while true {
            let token: String
            do { token = try await accessToken(refreshed) } catch {
                throw Failure(String(localized: "Sign in to cmux to use the agent."))
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 90
            request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            if let team { request.setValue(team, forHTTPHeaderField: "x-cmux-team") }
            request.httpBody = body
            try prepare(&request)
            let data: Data
            let response: URLResponse
            do { (data, response) = try await session.data(for: request) } catch is CancellationError {
                throw CancellationError()
            } catch {
                if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                throw Failure(String(localized: "Can't reach cmux Cloud: \(error.localizedDescription)"))
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401, !refreshed {
                refreshed = true
                continue
            }
            return (status, data)
        }
    }

    static func ordered<T: Equatable>(_ values: [T], first: T??) -> [T] {
        guard let first = first ?? nil, values.contains(first) else { return values }
        return [first] + values.filter { $0 != first }
    }

    /// The router's `{error: {code, message}}` (or Anthropic's `{error: {type, message}}`).
    static func routerError(_ data: Data) -> (code: String?, message: String) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, String(decoding: data.prefix(200), as: UTF8.self))
        }
        let error = object["error"] as? [String: Any] ?? object
        let code = (error["code"] as? String) ?? (error["type"] as? String)
        return (code, (error["message"] as? String) ?? "")
    }

    static func failure(status: Int, code: String?, message: String) -> Failure {
        switch (status, code) {
        case (401, _):
            Failure(String(localized: "cmux Cloud didn't accept this sign-in. Sign in again to use the agent."))
        case (402, _):
            Failure(String(localized: "The agent's models need cmux credits or a paid plan on this account."))
        case (403, _):
            Failure(String(localized: "This account can't use cmux's models here yet (\(message))."))
        case (429, _):
            Failure(String(localized: "This account reached today's limit for the agent's models."))
        default:
            Failure(String(localized: "The model router answered \(status)\(message.isEmpty ? "" : ": \(message)")."))
        }
    }
}

/// A small JSON value for the Messages request: built on the main actor, encoded once, `Sendable`.
public indirect enum JSONValueLite: Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([JSONValueLite])
    case object([String: JSONValueLite])

    var any: Any {
        switch self {
        case .string(let value): value
        case .number(let value): value
        case .bool(let value): value
        case .null: NSNull()
        case .array(let values): values.map(\.any)
        case .object(let values): values.mapValues(\.any)
        }
    }

    func encoded() throws -> Data { try JSONSerialization.data(withJSONObject: any, options: [.sortedKeys]) }

    /// `value` read from `JSONSerialization` output (unknown types become null).
    static func from(_ value: Any?) -> JSONValueLite {
        switch value {
        case let value as String: .string(value)
        case let value as NSNumber:
            CFGetTypeID(value) == CFBooleanGetTypeID() ? .bool(value.boolValue) : .number(value.doubleValue)
        case let value as [Any]: .array(value.map { from($0) })
        case let value as [String: Any]: .object(value.mapValues { from($0) })
        default: .null
        }
    }

    var stringValue: String? { if case .string(let value) = self { value } else { nil } }
    subscript(key: String) -> JSONValueLite? { if case .object(let values) = self { values[key] } else { nil } }
}
