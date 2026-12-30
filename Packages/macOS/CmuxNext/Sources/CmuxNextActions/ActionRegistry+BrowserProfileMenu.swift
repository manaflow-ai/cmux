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
        BrowserProfileClassifier.standard.isInternal(id: id, name: name)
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
    /// 3. Footer actions: **Add Profile…** and **New Incognito Window**.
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
}

/// Constructable UTF-8 fast-path classifier for internal/automation browser profiles.
nonisolated struct BrowserProfileClassifier: Sendable {
    static let standard = BrowserProfileClassifier(agentProfileID: ActionRegistry.agentBrowserProfileID)

    let agentProfileID: String
    private let agentProfileIDBytes: [UInt8]
    private let prefixes = ["lab-", "lab_", "e2e-", "e2e_", "test-", "test_", "probe-", "probe_", "smoke-", "smoke_"]
    private let markers = ["-lab-", "_lab_"]
    private let suffixes = ["-lab", "_lab", "-probe", "_probe"]

    init(agentProfileID: String) {
        self.agentProfileID = agentProfileID
        self.agentProfileIDBytes = Array(agentProfileID.utf8)
    }

    func isInternal(id: String, name: String) -> Bool {
        if matchesAgentProfileID(id) { return true }
        var nameCopy = name
        let asciiResult: Bool? = nameCopy.withUTF8 { bytes in
            for byte in bytes where byte >= 0x80 { return nil }
            return isInternalASCII(bytes)
        }
        if let asciiResult { return asciiResult }
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        if prefixes.contains(where: { lowered.hasPrefix($0) }) { return true }
        if markers.contains(where: { lowered.contains($0) }) { return true }
        return suffixes.contains(where: { lowered.hasSuffix($0) })
    }

    private func matchesAgentProfileID(_ id: String) -> Bool {
        var copy = id
        let asciiMatch: Bool? = copy.withUTF8 { bytes in
            guard bytes.count == agentProfileIDBytes.count else {
                for b in bytes where b >= 0x80 { return nil }
                return false
            }
            for i in 0..<agentProfileIDBytes.count {
                let b = bytes[i]
                if b >= 0x80 { return nil }
                let lower = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                if lower != agentProfileIDBytes[i] { return false }
            }
            return true
        }
        return asciiMatch ?? (id.lowercased() == agentProfileID)
    }

    private func isInternalASCII(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        @inline(__always) func isSpace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
        @inline(__always) func fold(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b }
        @inline(__always) func isSep(_ b: UInt8) -> Bool { b == 0x2D || b == 0x5F }
        var start = 0
        var end = bytes.count
        while start < end && isSpace(bytes[start]) { start += 1 }
        while end > start && isSpace(bytes[end - 1]) { end -= 1 }
        let len = end - start
        guard len >= 4 else { return false }
        let b0 = fold(bytes[start]), b1 = fold(bytes[start + 1]), b2 = fold(bytes[start + 2]), b3 = fold(bytes[start + 3])
        if isSep(b3) {
            if (b0 == 0x6C && b1 == 0x61 && b2 == 0x62) || (b0 == 0x65 && b1 == 0x32 && b2 == 0x65) { return true }
        } else if len >= 5 && isSep(bytes[start + 4]) {
            if b0 == 0x74 && b1 == 0x65 && b2 == 0x73 && b3 == 0x74 { return true }
        } else if len >= 6 && isSep(bytes[start + 5]) {
            let b4 = fold(bytes[start + 4])
            if (b0 == 0x70 && b1 == 0x72 && b2 == 0x6F && b3 == 0x62 && b4 == 0x65)
                || (b0 == 0x73 && b1 == 0x6D && b2 == 0x6F && b3 == 0x6B && b4 == 0x65) { return true }
        }
        if isSep(bytes[end - 4]) && fold(bytes[end - 3]) == 0x6C && fold(bytes[end - 2]) == 0x61 && fold(bytes[end - 1]) == 0x62 {
            return true
        }
        if len >= 6 && isSep(bytes[end - 6]) && fold(bytes[end - 5]) == 0x70 && fold(bytes[end - 4]) == 0x72
            && fold(bytes[end - 3]) == 0x6F && fold(bytes[end - 2]) == 0x62 && fold(bytes[end - 1]) == 0x65 {
            return true
        }
        if len >= 5 {
            for i in start...(end - 5) {
                let sep = bytes[i]
                if isSep(sep) && bytes[i + 4] == sep
                    && fold(bytes[i + 1]) == 0x6C && fold(bytes[i + 2]) == 0x61 && fold(bytes[i + 3]) == 0x62 {
                    return true
                }
            }
        }
        return false
    }
}
