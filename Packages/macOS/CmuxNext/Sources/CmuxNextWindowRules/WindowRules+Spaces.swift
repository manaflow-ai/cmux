/// The spaces ops' methods and types are generated from cmux-tui/spec/window-rules-ops.json
/// (WindowRulesFrontPlugin); these are the replies with a custom decoder and the defaults run's result.
extension WindowRules {
    /// A change to a space's directory.
    public nonisolated enum CwdChange: Decodable, Equatable, Sendable {
        case clear, set(String)

        private enum CodingKeys: String, CodingKey { case kind, path }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if try container.decode(String.self, forKey: .kind) == "clear" {
                self = .clear
            } else {
                self = .set(try container.decode(String.self, forKey: .path))
            }
        }
    }

    /// The fields a run names: `cwd` and `env` nil when not named, `.some(nil)` when named with a
    /// value that is not text; `cwd` comes with `~` already expanded. Nil when the FFI does not answer.
    public func spaceDefaults(cwd: String??, env: String??) -> Result<DefaultsPatch, DefaultsRefusal>? {
        guard let reply = spaceDefaultsAnswer(cwd: cwd.map { SpaceArgument(text: $0) }, env: env.map { SpaceArgument(text: $0) })
        else { return nil }
        if let patch = reply.patch { return .success(patch) }
        return reply.refusal.map { .failure($0) }
    }

    /// What a Delete Space run asks.
    public nonisolated enum SpaceDelete: Decodable, Equatable, Sendable {
        /// Runs without asking.
        case runs
        /// Read what the closing terminals run, then ask again with them.
        case readPrograms
        case prompt([String])

        private enum CodingKeys: String, CodingKey { case ask, programs }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .ask) {
            case "readPrograms": self = .readPrograms
            case "prompt": self = .prompt(try container.decode([String].self, forKey: .programs))
            default: self = .runs
            }
        }
    }
}
