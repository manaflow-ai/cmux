import Foundation

// A helper's access to cmux itself (PROTOCOL.md, "Using cmux from a helper"): what cmux lets the helper do over its
// control socket and command line. cmux decides the level and tells the helper; nothing a helper sends sets one.

extension RemoteLayerMessage {
    /// How much of cmux a helper may use, in order: ``none`` < ``see`` < ``control``.
    ///
    /// - ``none``: nothing (every helper, until the person grants more).
    /// - ``see``: read workspaces, panes, tabs, titles, agents' status and change events. No terminal or chat text, and
    ///   no changes.
    /// - ``control``: everything the `cmux` command line can do, except what only the person may do.
    ///
    /// A level this build does not know (a newer cmux's) decodes as ``none``.
    public enum AccessLevel: String, Codable, Equatable, Sendable, Comparable, CaseIterable {
        case none
        case see
        case control

        public init(from decoder: any Decoder) throws {
            let text = try decoder.singleValueContainer().decode(String.self)
            self = AccessLevel(rawValue: text) ?? AccessLevel.none
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        private var rank: Int {
            switch self {
            case .none: 0
            case .see: 1
            case .control: 2
            }
        }

        public static func < (left: AccessLevel, right: AccessLevel) -> Bool {
            left.rank < right.rank
        }
    }

    /// `hello.cmux`: what this cmux lets the helper use, as the pane connects. Absent from an older cmux.
    ///
    /// `access` is the level in effect now. `blocked` says why a level the person granted is not in effect (`preview`:
    /// a new local build the person has not accepted; `not_sealed`: code that is not sealed). `socket` is cmux's
    /// control socket, `cli` its `cmux` executable and `env` the variables to set when running `cli`; the three are
    /// present only when `access` is `see` or `control`.
    public struct CmuxAccess: Codable, Equatable, Sendable {
        public var api: Int
        public var access: AccessLevel
        public var blocked: String?
        public var socket: String?
        public var cli: String?
        public var env: [String: String]?
        public init(api: Int = 1, access: AccessLevel, blocked: String? = nil, socket: String? = nil, cli: String? = nil,
                    env: [String: String]? = nil) {
            self.api = api
            self.access = access
            self.blocked = blocked
            self.socket = socket
            self.cli = cli
            self.env = env
        }

        private enum CodingKeys: String, CodingKey { case api, access, blocked, socket, cli, env }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            api = try container.decodeIfPresent(Int.self, forKey: .api) ?? 1
            access = try container.decode(AccessLevel.self, forKey: .access)
            blocked = try container.decodeIfPresent(String.self, forKey: .blocked)
            socket = try container.decodeIfPresent(String.self, forKey: .socket)
            cli = try container.decodeIfPresent(String.self, forKey: .cli)
            env = try container.decodeIfPresent([String: String].self, forKey: .env)
        }
    }

    /// cmux to helper: the helper's access changed (granted, widened, narrowed, removed, a build accepted). The fields
    /// of ``CmuxAccess`` without `api`, replacing what the helper knew whole. `request` and `answer` (optional) mark it
    /// as the answer to an `accessRequest` with that id: `granted`, `declined`, `timed_out` or `refused`. Not input: no
    /// ack.
    public struct Access: Codable, Equatable, Sendable {
        public var access: AccessLevel
        public var blocked: String?
        public var socket: String?
        public var cli: String?
        public var env: [String: String]?
        public var request: Int?
        public var answer: String?
        public init(access: AccessLevel, blocked: String? = nil, socket: String? = nil, cli: String? = nil,
                    env: [String: String]? = nil, request: Int? = nil, answer: String? = nil) {
            self.access = access
            self.blocked = blocked
            self.socket = socket
            self.cli = cli
            self.env = env
            self.request = request
            self.answer = answer
        }
    }
}
