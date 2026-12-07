public import AppKit

/// The profile the menu's first row shows: today only the current one
/// (real profiles are a later lane).
public nonisolated struct ProfileMenuProfile: Sendable, Hashable {
    public var name: String

    public init(name: String) {
        self.name = name
    }
}

/// Builds the sidebar profile menu (`ProfileMenuSpec`): native rows, each a
/// registry item (its effective shortcut from the key bindings, its run
/// through `ActionMenuTarget`), SF Symbols on the top-level rows. Rows whose
/// action this build does not register are left out, and so is a submenu
/// left with no row.
@MainActor public struct ProfileMenuBuilder {
    public let registry: ActionRegistry

    public init(registry: ActionRegistry) {
        self.registry = registry
    }

    /// The menu (``ProfileMenuSpec``): the current profile's row (its `avatar`, clicking opens Settings > Accounts
    /// when bound), New Workspace and New Window with their shortcuts, Settings…, Usage (when available), Cloud and
    /// Check for Updates…, then Help. ``addAccountRows(to:who:avatar:)`` swaps the profile's row for the signed-in person's
    /// row (opening Settings > Accounts) plus a top-level Team Management submenu row when teams exist, and ends the
    /// menu with Sign Out or Sign In.
    public func make(profile: ProfileMenuProfile, avatar: NSImage? = nil, spec: ProfileMenuSpec = ProfileMenuSpec()) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = true
        menu.addItem(profileRow(profile, avatar: avatar, accounts: spec.accounts))
        let sections: [[NSMenuItem]] = [
            spec.creation.compactMap(row),
            [spec.settings, spec.usage, spec.cloud, spec.updates].compactMap(availableRow),
            helpRow(spec.help).map { [$0] } ?? [],
        ]
        for section in sections where !section.isEmpty {
            menu.addItem(.separator())
            section.forEach(menu.addItem)
        }
        Self.keepOneTextColumn(menu)
        return menu
    }

    /// The account rows. Signed in (`who` is the name, then the email), the profile's row becomes who it is: their
    /// picture or account symbol, the name with the email under it, clicking opens Settings > Accounts (`accounts.show`).
    /// Right under it, when teams exist, sits the active team as a top-level submenu row (its name, icon, and quiet
    /// subtitle) opening the team switcher rows (`openTeamPicker`, active checked) followed by a separator and the
    /// bound team management actions (`Manage Team & Members…`, `Billing…`, `Create Team…`). Sign Out ends the menu.
    /// Signed out (`who` nil), Sign In ends it and the profile's row stays.
    ///
    /// `signInBackend` is what Sign In signs in to ("Signs in to cmux.com"): Sign In's second line where
    /// the system draws one (macOS 14.4), else a line of its own under it.
    /// `accountFirst` (`sidebar.profileMenu.style: "account"`): the menu becomes ``makeAccount(who:avatar:spec:signInBackend:)``'s.
    public func addAccountRows(to menu: NSMenu, who: [String]?, avatar: NSImage? = nil, spec: ProfileMenuSpec = ProfileMenuSpec(),
                               signInBackend: String? = nil, accountFirst: Bool = false) {
        if accountFirst {
            menu.removeAllItems()
            Self.takeRows(of: makeAccount(who: who, avatar: avatar, spec: spec, signInBackend: signInBackend)).forEach(menu.addItem)
            return
        }
        defer { Self.keepOneTextColumn(menu) }
        if let item = authRow(signedIn: who != nil) {
            // In Help's section, as the Codex menu's Log out; else a section of its own.
            if let last = menu.items.last, last.identifier?.rawValue != "profileMenu.help" { menu.addItem(.separator()) }
            menu.addItem(item)
            if who == nil, let signInBackend { Self.addBackendLine(signInBackend, to: item, in: menu) }
        }
        guard let who, let name = who.first else { return }
        if let first = menu.items.first, first.identifier?.rawValue == "profileMenu.currentProfile" {
            menu.removeItem(first)
        }
        var header: [NSMenuItem] = [
            personRow(name: name, email: who.count > 1 ? who[1] : nil, avatar: avatar, accounts: spec.accounts),
        ]
        if let team = teamMenuRow(management: spec.teamManagement) {
            header.append(team)
        }
        if let first = menu.items.first, !first.isSeparatorItem {
            header.append(.separator())
        }
        for (offset, item) in header.enumerated() {
            menu.insertItem(item, at: offset)
        }
    }

    /// The account menu (`sidebar.profileMenu.style: "account"`, Leo, ask-aad661801e: "make customization for codex,
    /// t3code, claude code app (everything)"): the person first, as the Claude Code and Codex apps' account menus.
    /// Signed in (`who` is the name, then the email), the first row is who it is: their picture, the name with the
    /// email under it, opening Accounts… (every signed-in account, add one, switch). Under it, every team the
    /// account may work in, the active one checked, a click switching to it (`teamRows`). Then Settings… and Usage,
    /// then Help ›, then Sign Out. Signed out, the first row is Accounts… and the menu ends with Sign In. The app
    /// rows (New Workspace, Extensions, History, Cloud, Check for Updates) stay in the app menu, the default.
    public func makeAccount(who: [String]?, avatar: NSImage? = nil, spec: ProfileMenuSpec = ProfileMenuSpec(),
                            signInBackend: String? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = true
        let person = row(spec.accounts)
        if let person, let who, let name = who.first {
            person.title = name
            if let avatar { person.image = avatar }
            person.identifier = NSUserInterfaceItemIdentifier("profileMenu.person")
            if #available(macOS 14.4, *), who.count > 1 { person.subtitle = who[1] }
        }
        let auth = authRow(signedIn: who != nil)
        let sections: [[NSMenuItem]] = [
            person.map { [$0] } ?? [],
            who == nil ? [] : teamRows(),
            [spec.settings, spec.usage].compactMap(availableRow),
            helpRow(spec.help).map { [$0] } ?? [],
            auth.map { [$0] } ?? [],
        ]
        for section in sections where !section.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            section.forEach(menu.addItem)
        }
        if who == nil, let signInBackend, let auth {
            Self.addBackendLine(signInBackend, to: auth, in: menu)
        }
        Self.keepOneTextColumn(menu)
        return menu
    }

    /// Sign In (signed out) or Sign Out, with the action's symbol; nil while the build does not bind it.
    private func authRow(signedIn: Bool) -> NSMenuItem? {
        let auth: ActionID = signedIn ? "palette.auth.signOut" : "palette.auth.signIn"
        guard let item = registry.makeMenuItem(for: auth) else { return nil }
        item.image = registry.descriptor(for: auth).flatMap { Self.symbol($0.symbol, label: item.title) ?? registry.rowIcon($0.symbol) }
        return item
    }

    /// `row(_:)` for an action this build can run now: a feature the build lacks (Usage without a local Chief) is
    /// left out, not drawn disabled.
    private func availableRow(_ spec: ProfileMenuSpec.Row) -> NSMenuItem? {
        guard registry.unavailableReason(for: spec.action) == nil else { return nil }
        return row(spec)
    }

    /// Sign In's backend line: its subtitle on macOS 14.4, else a disabled row under it.
    private static func addBackendLine(_ line: String, to item: NSMenuItem, in menu: NSMenu) {
        if #available(macOS 14.4, *) {
            item.subtitle = line
            return
        }
        let row = NSMenuItem(title: line, action: nil, keyEquivalent: "")
        row.isEnabled = false
        row.identifier = NSUserInterfaceItemIdentifier("profileMenu.signInBackend")
        menu.addItem(row)
    }

    /// Who is signed in: one row, their picture (or the account symbol), the name with the email under it where the
    /// system draws one (macOS 14.4), opening Settings > Accounts (`accounts.show`). No submenu.
    private func personRow(name: String, email: String?, avatar: NSImage?, accounts: ProfileMenuSpec.Row) -> NSMenuItem {
        let person = row(accounts) ?? {
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.image = Self.symbol(accounts.symbol, label: name)
            return item
        }()
        person.title = name
        person.keyEquivalent = ""
        person.keyEquivalentModifierMask = []
        if let avatar { person.image = avatar }
        person.identifier = NSUserInterfaceItemIdentifier("profileMenu.person")
        if #available(macOS 14.4, *), let email { person.subtitle = email }
        return person
    }

    /// The active team as a top-level submenu row right under the person row (when signed in and teams exist):
    /// active team name, icon (`person.2` or `person`), and quiet subtitle (`Team · NEXT Max` from the suggestion's
    /// `TeamRowText`), opening a submenu with the team switcher rows (`teamRows()`), a separator, and the bound team
    /// management actions (`Manage Team & Members…`, `Billing…`, `Create Team…`). Nil when no teams exist.
    private func teamMenuRow(management: [ProfileMenuSpec.Row]) -> NSMenuItem? {
        let action: ActionID = "openTeamPicker"
        guard registry.action(for: action) != nil, registry.unavailableReason(for: action) == nil else { return nil }
        let teams = registry.argumentSuggestions?(ActionSuggestions.cloudTeams) ?? []
        let active = registry.choiceState?(action, nil)
        let switcher = teamRows()
        guard let current = teams.first(where: { $0.value == active }) ?? teams.first, !switcher.isEmpty else { return nil }
        let item = NSMenuItem(title: current.title, action: nil, keyEquivalent: "")
        item.image = Self.symbol(current.symbol ?? "person.2", label: current.title)
        item.identifier = NSUserInterfaceItemIdentifier("profileMenu.teamMenu")
        if #available(macOS 14.4, *), let subtitle = current.subtitle, !subtitle.isEmpty {
            item.subtitle = subtitle
        }
        let sub = NSMenu(title: current.title)
        sub.autoenablesItems = true
        switcher.forEach(sub.addItem)
        let actions = management.compactMap(availableRow)
        if !actions.isEmpty {
            sub.addItem(.separator())
            actions.forEach(sub.addItem)
        }
        Self.keepOneTextColumn(sub)
        item.submenu = sub
        return item
    }

    /// Every team the account may work in, as Switch Active Team lists them, the active one
    /// checked (`choiceState`); none while the action is unbound or unavailable (signed out). No second line: every
    /// row of the submenu is a team, and the icon tells the person's own from a shared one.
    func teamRows() -> [NSMenuItem] {
        let action: ActionID = "openTeamPicker"
        guard registry.action(for: action) != nil, registry.unavailableReason(for: action) == nil else { return [] }
        let teams = registry.argumentSuggestions?(ActionSuggestions.cloudTeams) ?? []
        let active = registry.choiceState?(action, nil)
        return teams.compactMap { team in
            guard let item = registry.makeMenuItem(for: action) else { return nil }
            item.title = team.title
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            item.image = Self.symbol(team.symbol ?? "person.2", label: team.title)
            item.state = team.value == active ? .on : .off
            item.identifier = NSUserInterfaceItemIdentifier("profileMenu.team")
            item.representedObject = ActionMenuPayload(id: action, target: nil, arguments: ["team": .string(team.value)])
            return item
        }
    }

    /// The signed-out profile row: its avatar, clicking opens Settings > Accounts when bound. A checkmark and section
    /// header are unnecessary with one current profile.
    private func profileRow(_ profile: ProfileMenuProfile, avatar: NSImage?, accounts: ProfileMenuSpec.Row) -> NSMenuItem {
        let item = boundMenuItem(accounts.action) ?? NSMenuItem(title: profile.name, action: nil, keyEquivalent: "")
        item.title = profile.name
        item.keyEquivalent = ""
        item.keyEquivalentModifierMask = []
        item.image = avatar
        item.identifier = NSUserInterfaceItemIdentifier("profileMenu.currentProfile")
        return item
    }

    /// `menu`'s rows, removed from it so another menu can hold them (an item belongs to one menu).
    private static func takeRows(of menu: NSMenu?) -> [NSMenuItem] {
        guard let menu else { return [] }
        let items = menu.items
        menu.removeAllItems()
        return items
    }

    /// Help ›: the Help menu's rows this build binds; nil with none.
    private func helpRow(_ actions: [ActionID]) -> NSMenuItem? {
        let rows = actions.compactMap(boundMenuItem)
        guard !rows.isEmpty else { return nil }
        let title = ProfileMenuSpec.helpTitle
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = Self.symbol(ProfileMenuSpec.helpSymbol, label: title)
        item.identifier = NSUserInterfaceItemIdentifier("profileMenu.help")
        let sub = NSMenu(title: title)
        sub.autoenablesItems = true
        rows.forEach(sub.addItem)
        item.submenu = sub
        return item
    }

    private func row(_ row: ProfileMenuSpec.Row) -> NSMenuItem? {
        guard let item = boundMenuItem(row.action) else { return nil }
        if let title = row.title { item.title = title }
        item.image = Self.symbol(row.symbol, label: item.title)
        return item
    }

    /// One text column (design/grid.md 5.3: "a row without an icon still starts its text on
    /// `text`"). AppKit starts a row's title after that row's own image, so in a menu where some
    /// rows have an icon, a row without one (the account's name and email, Sign Out, a profile
    /// with no avatar) starts its text an icon's width left of the others. Such a row gets an
    /// empty image the size of the grid's icon box: every row's text on one column, and the
    /// header lines read as the rows' labels, not as a column of their own.
    static func keepOneTextColumn(_ menu: NSMenu) {
        let rows = menu.items.filter { !$0.isSeparatorItem && $0.view == nil }
        guard rows.contains(where: { $0.image != nil }) else { return }
        for row in rows where row.image == nil { row.image = emptyIcon() }
    }

    /// An empty image in the grid's icon box (`MenuMetrics.iconSize`, kept in step by
    /// `ProfileMenuColumnTests`), so `themeRows` leaves it as it is.
    static func emptyIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: emptyIconSide, height: emptyIconSide))
        image.isTemplate = true
        return image
    }

    /// `MenuMetrics.iconSize` (CmuxNextDesign, which this module does not import).
    static let emptyIconSide: CGFloat = 14

    /// `makeMenuItem(for:)` for an action this build registers.
    private func boundMenuItem(_ id: ActionID) -> NSMenuItem? {
        guard registry.action(for: id) != nil else { return nil }
        return registry.makeMenuItem(for: id)
    }

    private static func symbol(_ name: String, label: String) -> NSImage? {
        // A template at the menu font's size, as every right-click row's symbol (`ActionRegistry.menuIcon`). The glass
        // menu draws it in the secondary ink, the Codex account menu's quiet icons.
        let configuration = NSImage.SymbolConfiguration(pointSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular, scale: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(configuration)
        image?.isTemplate = true
        return image
    }
}
