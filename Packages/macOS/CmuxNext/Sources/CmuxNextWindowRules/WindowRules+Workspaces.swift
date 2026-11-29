/// The workspace, screen and group verbs' rules (cmux-window-rules `workspaces`): bulk closes and
/// their question, the question each destructive action asks, description and status writes, a
/// workspace's directory, going to a group, a group's chain, screen closes and moves.
extension WindowRules {
    /// The one window that lists every closing row (`owners`: each row's window); `spans` when they span windows.
    public func rowsWindow(_ owners: [String?]) -> (spans: Bool, window: String?) {
        struct Request: Encodable { var owners: [String?] }
        struct Reply: Decodable { var spans: Bool, window: String? }
        guard let reply = call("window_workspace_rows_window", Request(owners: owners), as: Reply.self) else { return (true, nil) }
        return (reply.spans, reply.window)
    }

    /// The question a destructive action's run asks (the Cloud prompts are asked before this).
    public nonisolated enum Confirmation: String, Decodable, Sendable {
        case inHandler, groupWorkspaces, stash, bulkClose, browserProfileDelete, agentExtensions, spaceDelete,
             spaceClearDefaults, remoteInstall, tabGroupClose, killProcess, deleteChief, leaveConversation
        /// No question: the action runs.
        case noQuestion = "none"
    }

    /// One field of `workspace.update`.
    public nonisolated enum FieldChange: Decodable, Equatable, Sendable {
        case unchanged, clear, set(String)

        private enum CodingKeys: String, CodingKey { case kind, value }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .kind) {
            case "clear": self = .clear
            case "set": self = .set(try container.decode(String.self, forKey: .value))
            default: self = .unchanged
            }
        }
    }

    /// The write of `verb`, or the status choices when its status is none of them (nil: the FFI does not answer).
    public func notes(_ verb: NotesVerb) -> Result<NotesUpdate, NotesChoices>? {
        struct Request: Encodable { var verb: String, text: String?, current: String?, status: String? }
        struct Reply: Decodable { var update: NotesUpdate?, choices: [String]? }
        let request = switch verb {
        case .describe(let text): Request(verb: "describe", text: text, current: nil, status: nil)
        case .clearDescription: Request(verb: "clearDescription", text: nil, current: nil, status: nil)
        case .markDone: Request(verb: "markDone", text: nil, current: nil, status: nil)
        case .cycleStatus(let current): Request(verb: "cycleStatus", text: nil, current: current, status: nil)
        case .setStatus(let status): Request(verb: "setStatus", text: nil, current: nil, status: status)
        }
        guard let reply = call("window_workspace_notes", request, as: Reply.self) else { return nil }
        if let update = reply.update { return .success(update) }
        return .failure(NotesChoices(choices: reply.choices ?? []))
    }

    /// The values Set Workspace Status takes, for its refusal.
    public nonisolated struct NotesChoices: Error, Equatable, Sendable {
        public var choices: [String]

        public init(choices: [String]) { self.choices = choices }
    }

    /// Going to a group of `workspaces` (id, still being created) with `items` other items.
    public func groupFocus(collapsed: Bool, pinned: Bool, workspaces: [(id: String, pending: Bool)], items: Int) -> FocusPlan? {
        struct Row: Encodable { var id: String, pending: Bool }
        struct Request: Encodable { var collapsed: Bool, pinned: Bool, workspaces: [Row], items: Int }
        let request = Request(collapsed: collapsed, pinned: pinned, workspaces: workspaces.map { Row(id: $0.id, pending: $0.pending) }, items: items)
        return call("window_workspace_group_focus", request, as: FocusPlan.self)
    }

    /// Where Move Screen Left/Right puts screen `index`; nil at the edge.
    public func screenMove(_ index: Int, by offset: Int, count: Int) -> Int? {
        struct Request: Encodable { var index: Int, offset: Int, count: Int }
        return call("window_workspace_screen_move", Request(index: index, offset: offset, count: count), as: Index.self)?.index
    }

    /// Where Move Screen Group Left/Right puts `group` among `screens` (group, pinned); nil at the edge.
    public func screenGroupMove(_ group: String, forward: Bool, screens: [(group: String?, pinned: Bool)]) -> Int? {
        struct Screen: Encodable { var group: String?, pinned: Bool }
        struct Request: Encodable { var group: String, forward: Bool, screens: [Screen] }
        let request = Request(group: group, forward: forward, screens: screens.map { Screen(group: $0.group, pinned: $0.pinned) })
        return call("window_workspace_screen_group_move", request, as: Index.self)?.index
    }
}

extension WindowRules.ClosePrompt {
    public nonisolated enum Title: Decodable, Equatable, Sendable {
        case given, one, count(Int)

        private enum CodingKeys: String, CodingKey { case kind, count }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .kind) {
            case "given": self = .given
            case "one": self = .one
            default: self = .count(try container.decode(Int.self, forKey: .count))
            }
        }
    }
    public nonisolated enum Body: Decodable, Equatable, Sendable {
        /// The programs still running, unique and sorted.
        case running([String])
        /// No window stays to undo it.
        case noUndo(incognito: Bool)

        private enum CodingKeys: String, CodingKey { case kind, programs, incognito }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if try container.decode(String.self, forKey: .kind) == "running" {
                self = .running(try container.decode([String].self, forKey: .programs))
            } else {
                self = .noUndo(incognito: try container.decode(Bool.self, forKey: .incognito))
            }
        }
    }
}
