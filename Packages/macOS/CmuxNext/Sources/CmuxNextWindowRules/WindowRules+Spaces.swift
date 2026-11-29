/// The space verbs' rules (cmux-window-rules `workspaces`): `space.setDefaults` arguments and the
/// questions of Delete Space and Clear Space Terminal Defaults.
extension WindowRules {
    /// The fields a run names: `cwd` and `env` nil when not named, `.some(nil)` when named with a
    /// value that is not text; `cwd` comes with `~` already expanded. Nil when the FFI does not answer.
    public func spaceDefaults(cwd: String??, env: String??) -> Result<DefaultsPatch, DefaultsRefusal>? {
        struct Argument: Encodable { var text: String? }
        struct Request: Encodable { var cwd: Argument?, env: Argument? }
        struct Reply: Decodable { var patch: DefaultsPatch?, refusal: DefaultsRefusal? }
        let request = Request(cwd: cwd.map { Argument(text: $0) }, env: env.map { Argument(text: $0) })
        guard let reply = call("window_workspace_space_defaults", request, as: Reply.self) else { return nil }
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
