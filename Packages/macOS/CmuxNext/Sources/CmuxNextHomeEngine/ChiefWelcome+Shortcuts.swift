public import CmuxNextActions
internal import CmuxNextHomeModel

extension ChiefWelcome {
    /// One shortcut line, using the keys and title the action registry shows.
    public nonisolated struct Shortcut: Sendable, Equatable {
        /// The shortcut's display text, including any user rebind; a chord's first key.
        public var keys: String
        /// A chord's second key (`S` after `⌘J`), or nil for a single shortcut.
        public var then: String?
        /// The localized action title.
        public var title: String

        /// A shortcut with its displayed `keys`, a chord's second key `then`, and localized `title`.
        public init(keys: String, then: String? = nil, title: String) {
            self.keys = keys
            self.then = then
            self.title = title
        }
    }

    /// The welcome with `registry`'s current shortcuts; unbound actions are left out. `anyAppOn`:
    /// whether Start Agent from Any App's system-wide key is on now (no link to turn it on). The actions
    /// and their order are `welcome.shortcutActions`: the shortcuts people use every day (cmux#48416),
    /// then Start Agent from Any App, whose key is off until the person turns it on.
    @MainActor public static func text(_ registry: ActionRegistry, anyAppOn: Bool = false) -> String {
        let actions = welcomeRule("welcome.shortcutActions", HomeRules.Empty(), fallback: HomeRules.WelcomeShortcutActions(
            actions: [], anyAppAction: "", anyAppLink: ""))
        let shortcut = { (id: String) -> Shortcut? in
            let action = ActionID(rawValue: id)
            guard let steps = registry.shortcutSteps(for: action), let title = registry.descriptor(for: action)?.title else { return nil }
            let reply = welcomeRule("welcome.shortcut", HomeRules.WelcomeShortcutRequest(steps: steps, title: title),
                                    fallback: HomeRules.WelcomeShortcutReply(shortcut: nil))
            return reply.shortcut.map { Shortcut(keys: $0.keys, then: $0.then, title: $0.title) }
        }
        return text(shortcuts: actions.actions.compactMap(shortcut), anyApp: shortcut(actions.anyAppAction), anyAppOn: anyAppOn)
    }

    /// The about message's Markdown, kept short: one line on what Chief does, then how to use cmux (its shortcuts).
    /// `anyApp` (Start Agent from Any App) ends the shortcut list, with a link that turns its key on unless `anyAppOn`
    /// (`welcome.aboutText`).
    public nonisolated static func text(shortcuts: [Shortcut], anyApp: Shortcut? = nil, anyAppOn: Bool = false) -> String {
        let input = HomeRules.WelcomeAboutRequest(
            about: HomeStrings.chiefWelcomeAbout, shortcuts: shortcuts.map(\.wire), anyApp: anyApp?.wire, anyAppOn: anyAppOn,
            heading: HomeStrings.chiefWelcomeShortcuts, chordFormat: HomeStrings.chiefWelcomeChordFormat,
            anyAppFormat: HomeStrings.chiefWelcomeAnyAppFormat)
        return welcomeRule("welcome.aboutText", input, fallback: HomeRules.WelcomeAboutReply(text: HomeStrings.chiefWelcomeAbout)).text
    }
}

extension ChiefWelcome.Shortcut {
    nonisolated var wire: HomeRules.WelcomeShortcut { HomeRules.WelcomeShortcut(keys: keys, then: then, title: title) }
}
