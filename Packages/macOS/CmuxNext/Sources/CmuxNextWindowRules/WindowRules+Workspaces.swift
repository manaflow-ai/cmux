/// The workspace ops' methods and types are generated from cmux-tui/spec/window-rules-ops.json
/// (WindowRulesFrontPlugin); these are the answers with a custom decoder and the calls that adapt
/// the app's values.
extension WindowRules {
    /// The one window that lists every closing row (`owners`: each row's window); `spans` when they span windows.
    public func rowsWindow(_ owners: [String?]) -> (spans: Bool, window: String?) {
        rowsWindowAnswer(owners) ?? (true, nil)
    }

    /// A workspace close's question.
    public nonisolated struct ClosePrompt: Decodable, Equatable, Sendable {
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

        public var title: Title
        public var body: Body
        /// "Don't ask again" turns `app.warnBeforeClosingTab` off.
        public var suppressesWarning: Bool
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

    /// A description or status action's run.
    public nonisolated enum NotesVerb: Sendable {
        case describe(String?), clearDescription, markDone, cycleStatus(current: String?), setStatus(String?)
    }

    /// The write of `verb`, or the status choices when its status is none of them (nil: the FFI does not answer).
    public func notes(_ verb: NotesVerb) -> Result<NotesUpdate, NotesChoices>? {
        let reply = switch verb {
        case .describe(let text): notesAnswer(verb: "describe", text: text, current: nil, status: nil)
        case .clearDescription: notesAnswer(verb: "clearDescription", text: nil, current: nil, status: nil)
        case .markDone: notesAnswer(verb: "markDone", text: nil, current: nil, status: nil)
        case .cycleStatus(let current): notesAnswer(verb: "cycleStatus", text: nil, current: current, status: nil)
        case .setStatus(let status): notesAnswer(verb: "setStatus", text: nil, current: nil, status: status)
        }
        guard let reply else { return nil }
        if let update = reply.update { return .success(update) }
        return .failure(NotesChoices(choices: reply.choices ?? []))
    }

    /// Going to a group of `workspaces` (id, still being created) with `items` other items.
    public func groupFocus(collapsed: Bool, pinned: Bool, workspaces: [(id: String, pending: Bool)], items: Int) -> FocusPlan? {
        groupFocusPlan(collapsed: collapsed, pinned: pinned, workspaces: workspaces.map { GroupRow(id: $0.id, pending: $0.pending) }, items: items)
    }

    /// Where Move Screen Group Left/Right puts `group` among `screens` (group, pinned); nil at the edge.
    public func screenGroupMove(_ group: String, forward: Bool, screens: [(group: String?, pinned: Bool)]) -> Int? {
        screenGroupMoveAnswer(group, forward: forward, screens: screens.map { GroupScreen(group: $0.group, pinned: $0.pinned) })
    }
}
