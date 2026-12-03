public import Foundation

extension AgentSessionAttachClient {
    /// The non-secret metadata sent with the endpoint key.
    public struct LaunchEndpoint: Decodable, Sendable, Equatable {
        public enum Kind: String, Decodable, Sendable {
            case anthropic
            case openAI = "openai"
        }

        public let kind: Kind
        public let baseUrl: String
        public let models: [String]

        public init(kind: Kind, baseUrl: String, models: [String]) {
            self.kind = kind
            self.baseUrl = baseUrl
            self.models = models
        }

        var wire: [String: any Sendable] {
            ["kind": kind.rawValue, "baseUrl": baseUrl, "models": models]
        }
    }

    /// An explicit Claude credential source for a new owner Cloud chat.
    public enum ClaudeAuth: Equatable, Sendable {
        case own, team

        public var capability: String {
            switch self {
            case .own: AgentSessionAttachClient.startClaudeMachineLoginCapability
            case .team: AgentSessionAttachClient.startClaudeTeamRouteCapability
            }
        }
    }

    /// A start that needs the app's person key in that machine's acpmux (cx-0w0jj): `instance`
    /// is the acpmux run the app holds a key for, nil when it holds none.
    public struct PersonKey: Sendable, Equatable {
        public var instance: String?
        public init(instance: String?) { self.instance = instance }
    }

    /// `body(false)`, which asks `reconnect` when it throws, and runs `body(true)` (the last try)
    /// when that answers true. A cancelled call reconnects nothing and is not retried; a failure
    /// that is not the link's, or a link that does not come back, throws as it did.
    public static func retrying<T: Sendable>(_ body: @Sendable (_ last: Bool) async throws -> T, reconnect: Reconnect) async throws -> T {
        do {
            return try await body(false)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AgentSessionAttachError {
            throw error
        } catch {
            guard !Task.isCancelled, await reconnect() else { throw error }
            try Task.checkCancellation()
            return try await body(true)
        }
    }
}
