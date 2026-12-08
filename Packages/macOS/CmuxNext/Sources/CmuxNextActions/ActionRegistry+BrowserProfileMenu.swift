public import AppKit

/// Retained for caller compatibility; the browser toolbar's profile menu now uses one compact ``GlassMenu`` layout.
public nonisolated enum BrowserProfileMenuStyle: String, CaseIterable, Sendable {
    case card
    case cardFlat
    case list
}

extension ActionRegistry {
    /// Maximum number of quick-switch profiles shown directly at the top level of the browser profile menu.
    public nonisolated static let maxQuickBrowserProfiles = 5

    /// Fixed wire ID of cmux's built-in clean agent profile (`BrowserPageService.agentBrowserProfileID`).
    public nonisolated static let agentBrowserProfileID = "a9e70000-0000-4000-8000-00000000c0de"

    /// Profiles created for internal agent automation, lab sandboxes, or test probes are tucked under
    /// **Other Profiles** so the top-level switcher stays focused on the user's real profiles.
    public nonisolated static func isInternalBrowserProfile(id: String, name: String) -> Bool {
        if id.lowercased() == agentBrowserProfileID { return true }
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        let prefixes = ["lab-", "lab_", "e2e-", "e2e_", "test-", "test_", "probe-", "probe_", "smoke-", "smoke_"]
        if prefixes.contains(where: { lowered.hasPrefix($0) }) { return true }
        let markers = ["-lab-", "_lab_"]
        if markers.contains(where: { lowered.contains($0) }) { return true }
        let suffixes = ["-lab", "_lab", "-probe", "_probe"]
        return suffixes.contains(where: { lowered.hasSuffix($0) })
    }

    /// Combines persisted frecency scores with open browser tab profile IDs (+0.5 per open tab).
    public nonisolated static func combineBrowserProfileScores(frecency: [String: Double], openTabProfiles: [String]) -> [String: Double] {
        var scores = frecency.filter { $0.value > 0.01 }
        for id in openTabProfiles { scores[id, default: 0] += 0.5 }
        return scores
    }

    /// Splits switchable profiles (excluding `current`) into at most `limit` top-level profiles ranked by descending
    /// usage score (stable on ties), overflow user profiles, and hidden internal/test profiles.
    public nonisolated static func partitionBrowserProfiles(
        current: String,
        profiles: [(id: String, title: String)],
        scores: [String: Double] = [:],
        limit: Int = maxQuickBrowserProfiles
    ) -> (quick: [(id: String, title: String)], overflow: [(id: String, title: String)], internalProfiles: [(id: String, title: String)]) {
        var regular: [(offset: Int, profile: (id: String, title: String))] = []
        var internalProfiles: [(id: String, title: String)] = []
        for (offset, profile) in profiles.enumerated() where profile.id != current {
            if isInternalBrowserProfile(id: profile.id, name: profile.title) {
                internalProfiles.append(profile)
            } else {
                regular.append((offset, profile))
            }
        }
        regular.sort { lhs, rhs in
            let leftScore = scores[lhs.profile.id, default: 0]
            let rightScore = scores[rhs.profile.id, default: 0]
            if leftScore != rightScore { return leftScore > rightScore }
            return lhs.offset < rhs.offset
        }
        let capped = max(0, limit)
        let ordered = regular.map(\.profile)
        return (
            quick: Array(ordered.prefix(capped)),
            overflow: Array(ordered.dropFirst(capped)),
            internalProfiles: internalProfiles
        )
    }

    /// The browser toolbar's profile button menu for the tab `tabKey`, designed for cmux's ``GlassMenu``:
    ///
    /// 1. Current profile header (avatar, name, and why this tab has it — non-interactive).
    /// 2. Up to ``maxQuickBrowserProfiles`` recent/most-used profiles, each switching with `profileSwitchAction`.
    ///    Overflow and internal/test profiles tuck cleanly into **Other Profiles** (omitted when empty).
    /// 3. Footer actions: **Add Profile…**, **New Incognito Window**, and **Manage Profiles…**.
    ///
    /// Every clickable row runs a registered command-palette action (`MenuPaletteParityTests`).
    public func makeBrowserProfileMenu(
        tabKey: String,
        current: String,
        profiles: [(id: String, title: String)],
        profileActions: Bool = true,
        header: (title: String, subtitle: String?, image: NSImage?)? = nil,
        workspace: String? = nil,
        style: BrowserProfileMenuStyle = .card,
        account: (name: String, image: NSImage?)? = nil,
        images: [String: NSImage] = [:],
        profileSwitchAction: ActionID = "browserProfile.moveTab",
        usageScores: [String: Double] = [:]
    ) -> NSMenu {
        _ = (profileActions, workspace, style, account)
        let target = ActionTargetRef(kind: .tab, id: tabKey)
        let menu = NSMenu()

        if let header {
            let item = NSMenuItem(title: header.title, action: nil, keyEquivalent: "")
            item.image = header.image
            if #available(macOS 14.4, *) { item.subtitle = header.subtitle }
            item.isEnabled = false
            item.identifier = Self.browserProfileHeaderID
            menu.addItem(item)
        } else if let active = profiles.first(where: { $0.id == current }) {
            let item = NSMenuItem(title: active.title, action: nil, keyEquivalent: "")
            item.state = .on
            item.image = images[active.id]
            item.isEnabled = false
            item.identifier = Self.browserProfileHeaderID
            menu.addItem(item)
        }

        func profileRow(_ profile: (id: String, title: String)) -> NSMenuItem? {
            guard let item = makeContextMenuItem(
                for: profileSwitchAction,
                in: .browserPage,
                target: target,
                arguments: ["browserProfile": .string(profile.id)],
                title: profile.title
            ) else { return nil }
            item.image = images[profile.id]
            return item
        }

        let partitioned = Self.partitionBrowserProfiles(current: current, profiles: profiles, scores: usageScores)
        var switchSection: [NSMenuItem] = partitioned.quick.compactMap(profileRow)

        let overflowRows = partitioned.overflow.compactMap(profileRow)
        let internalRows = partitioned.internalProfiles.compactMap(profileRow)
        if !overflowRows.isEmpty || !internalRows.isEmpty {
            let other = NSMenuItem(title: Self.browserProfileOtherProfiles, action: nil, keyEquivalent: "")
            other.image = rowIcon("person.2")
            other.identifier = Self.browserProfileOtherProfilesID
            let submenu = NSMenu(title: other.title)
            overflowRows.forEach(submenu.addItem)
            if !overflowRows.isEmpty && !internalRows.isEmpty { submenu.addItem(.separator()) }
            internalRows.forEach(submenu.addItem)
            Self.dropStraySeparators(submenu)
            if !submenu.items.isEmpty {
                other.submenu = submenu
                switchSection.append(other)
            }
        }

        if !switchSection.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            switchSection.forEach(menu.addItem)
        }

        var footer: [NSMenuItem] = []
        if let add = makeContextMenuItem(for: "browserProfile.new", in: .browserPage, target: target, title: Self.browserProfileAdd) {
            add.image = rowIcon("plus")
            footer.append(add)
        }
        if let incognito = makeContextMenuItem(for: "newIncognitoWindow", in: .browserPage, target: target) {
            incognito.image = rowIcon("eyeglasses")
            footer.append(incognito)
        }
        if let manage = makeContextMenuItem(
            for: "openSettings",
            in: .browserPage,
            arguments: ["section": .string("profiles"), "setting": .string("card.browserProfiles")],
            title: Self.browserProfileManage
        ) {
            manage.image = rowIcon("gearshape")
            footer.append(manage)
        }

        if !footer.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            footer.forEach(menu.addItem)
        }

        Self.dropStraySeparators(menu)
        return menu
    }

    /// No separator pair, and none first or last (a part whose first or last row an administrator turned off).
    private static func dropStraySeparators(_ menu: NSMenu) {
        for item in menu.items.reversed() where item.isSeparatorItem {
            let index = menu.index(of: item)
            if index == 0 || index == menu.items.count - 1 || menu.items[index - 1].isSeparatorItem { menu.removeItem(item) }
        }
    }

    /// The header row's identifier (tests, UI automation).
    public static let browserProfileHeaderID = NSUserInterfaceItemIdentifier("browser.profileMenu.header")
    /// The "Other Profiles" submenu row's identifier.
    public static let browserProfileOtherProfilesID = NSUserInterfaceItemIdentifier("browser.profileMenu.otherProfiles")
    /// Retained identifier constants.
    public static let browserProfileAccountID = NSUserInterfaceItemIdentifier("browser.profileMenu.account")
    public static let browserProfileCustomizeID = NSUserInterfaceItemIdentifier("browser.profileMenu.customize")

    static var browserProfileAdd: String {
        String(localized: "menu.browserProfile.add", defaultValue: "Add Profile…",
               table: "BrowserProfileActions", bundle: .localizedModule)
    }

    static var browserProfileOtherProfiles: String {
        String(localized: "menu.browserProfile.otherProfiles", defaultValue: "Other Profiles",
               table: "BrowserProfileActions", bundle: .localizedModule)
    }

    static var browserProfileManage: String {
        String(localized: "menu.browserProfile.manage", defaultValue: "Manage Profiles…",
               table: "BrowserProfileActions", bundle: .localizedModule)
    }
}
