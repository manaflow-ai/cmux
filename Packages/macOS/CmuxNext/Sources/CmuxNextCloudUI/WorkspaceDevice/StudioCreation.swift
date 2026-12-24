import Foundation

/// All entry points make the same local objects first. Creating a draft
/// does not start an agent or allocate a workspace on the host.
nonisolated struct StudioCreation {
    var mode: StudioMode
    var agent: StudioAgent
    var template: String
    var name: String

    init(_ preferences: StudioPreferences, mode: StudioMode? = nil, name: String = "",
         agent: StudioAgent? = nil, template: String? = nil) {
        self.mode = mode ?? preferences.mode
        self.agent = agent ?? preferences.agent
        self.template = template ?? preferences.template
        self.name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
    }

    func workspace(id: String = StudioKey.make(), shell: String = StudioKey.make()) -> StudioWork {
        var panes = [StudioPane]()
        if mode != .terminal { panes.append(StudioPane(StudioTab(.chat, agent: agent))) }
        if mode != .chat { panes.append(StudioPane(StudioTab(.terminal, id: shell, agent: agent))) }
        return StudioWork(id: id, title: name, template: template, panes: panes, focused: panes[0].id)
    }

    static func validTemplate(_ name: String) -> Bool {
        name.isEmpty || name.range(of: #"^[a-z][a-z0-9-]{0,47}\z"#, options: .regularExpression) != nil
    }
}
