import AppKit
import CmuxNextActions
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextPalette
@testable import CmuxNextApp
import Testing

/// Menus and the command palette offer the same actions
/// (https://github.com/manaflow-ai/cmux/issues/42437). The browser toolbar's
/// profile menu ran private closures and offered only New and Rename, while
/// the palette (and the profile badge's menu) offered New Tab, New Window and
/// New Workspace with Browser Profile, Manage Extensions, Clear Browsing Data
/// and Delete. Every row a menu runs must be a palette row; a native AppKit
/// row names its palette action or why it has none.
@MainActor @Suite struct MenuPaletteParityTests {
    /// What a native (non-registry) menu row offers in the palette.
    enum NativeRow: Equatable {
        /// The palette row that does the same.
        case palette(ActionID)
        /// Acts on the focused text field or selection: running it from the palette would
        /// act on the palette's own field (Cut, Copy, Paste, Undo).
        case liveInput
        /// A standard macOS app-menu command that has no catalog row yet; the
        /// palette row needs a catalog addition (cmux-action-catalog step A).
        case awaitingCatalogRow
    }

    /// Every native row the menu bar keeps, by selector.
    static let nativeRows: [Selector: NativeRow] = [
        #selector(NSApplication.hide(_:)): .palette("showHideAllWindows"),
        #selector(NSApplication.hideOtherApplications(_:)): .awaitingCatalogRow,
        #selector(NSApplication.unhideAllApplications(_:)): .awaitingCatalogRow,
        #selector(NSWindow.performMiniaturize(_:)): .palette("minimizeWindow"),
        #selector(NSWindow.performZoom(_:)): .palette("zoomWindow"),
        Selector(("undo:")): .liveInput,
        Selector(("redo:")): .liveInput,
        #selector(NSText.cut(_:)): .liveInput,
        #selector(NSText.copy(_:)): .liveInput,
        #selector(NSText.paste(_:)): .liveInput,
        #selector(NSTextView.pasteAsPlainText(_:)): .liveInput,
        #selector(NSText.selectAll(_:)): .liveInput,
    ]

    static func services() -> AppServices {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        return services
    }

    /// The ids of every palette row, with every context fact present so a row that needs a focused
    /// object is listed too (the palette's own filter follows focus at run time). A bound row that
    /// cannot run in this bare fixture (no tab, no chat) is left out of the palette until it can,
    /// so the ids of the same catalog read unbound are the palette's reach.
    static func paletteIDs(_ registry: ActionRegistry) -> Set<ActionID> {
        registry.context = registry.descriptors.reduce(into: ActionContext()) { $0.formUnion($1.requires) }
        let catalog = ActionRegistry(catalog: registry.descriptors)
        catalog.context = registry.context
        return Set(RegistryPaletteProvider(registry: catalog, includeUnbound: true).makeItems().compactMap(\.actionID))
    }

    /// What one row runs: a registry action, a native selector, nothing (a header or a checked
    /// current choice), or something else (a private closure: a gap).
    enum Run: Equatable {
        case action(ActionID)
        case native(Selector)
        case none
        case other(String)
    }

    static func run(of item: NSMenuItem) -> Run {
        if let run = ActionRegistry.menuRun(of: item) { return .action(run.id) }
        if let raw = item.representedObject as? String, item.action == NSSelectorFromString("performAction:") {
            return .action(ActionID(rawValue: raw))
        }
        guard let action = item.action else { return .none }
        if item.target == nil || item.target is NSApplication || item.target is NSWindow { return .native(action) }
        return .other("\(type(of: item.target as Any)).\(action)")
    }

    /// Every row under `menu` with a path for messages.
    static func rows(_ menu: NSMenu, _ path: String) -> [(String, NSMenuItem)] {
        menu.items.flatMap { item -> [(String, NSMenuItem)] in
            if item.isSeparatorItem { return [] }
            let here = "\(path) > \(item.title)"
            if let stepper = item as? GlassMenuStepperItem {
                let parts = [stepper.decrement, stepper.increment, stepper.reset] + (stepper.trailingAction.map { [$0] } ?? [])
                return parts.map { ("\(here) > \($0.title)", $0) }
            }
            if let submenu = item.submenu { return rows(submenu, here) }
            return [(here, item)]
        }
    }

    /// The rows of `menus` that have no palette entry.
    static func gaps(in menus: [(String, NSMenu)], registry: ActionRegistry, palette: Set<ActionID>) -> [String] {
        var gaps: [String] = []
        for (name, menu) in menus {
            for (path, item) in rows(menu, name) {
                switch run(of: item) {
                case .none: continue
                case .action(let id):
                    if let gap = gap(id, registry: registry, palette: palette) { gaps.append("\(path): \(gap)") }
                case .native(let selector):
                    switch nativeRows[selector] {
                    case .palette(let id):
                        if let gap = gap(id, registry: registry, palette: palette) { gaps.append("\(path): \(gap)") }
                    case .liveInput, .awaitingCatalogRow: continue
                    case nil: gaps.append("\(path): native \(selector) names no palette row")
                    }
                case .other(let what):
                    gaps.append("\(path): runs \(what), not a palette action")
                }
            }
        }
        return gaps
    }

    /// Why `id` has no palette row, nil when it has one or declares why not.
    static func gap(_ id: ActionID, registry: ActionRegistry, palette: Set<ActionID>) -> String? {
        let id = registry.canonicalID(for: id)
        if palette.contains(id) { return nil }
        guard let descriptor = registry.descriptor(for: id) else { return "\(id) is not in the catalog" }
        // A declared exemption (a family member, the default engine's twin, a focus move) names the
        // palette row that covers it; debug actions are palette rows behind Internal Developer Mode.
        if descriptor.surfacePlan.palette.exemption != nil || descriptor.isDebugOnly { return nil }
        // A feature or setting that is off (Labs for the App Store) hides the row from menus too
        // (`ActionRegistry+Menus`), so neither surface offers it.
        if registry.disabledFeature(for: id) != nil || registry.settingOffReason(id) != nil { return nil }
        // The palette itself.
        if id == "commandPalette" { return nil }
        return "\(id) is not a palette row"
    }

    @Test func everyMenuBarRowHasAPaletteRow() {
        let services = Self.services()
        let palette = Self.paletteIDs(services.registry)
        let bar = MainMenu.make(registry: services.registry)
        let gaps = Self.gaps(in: [("menu bar", bar)], registry: services.registry, palette: palette)
        #expect(gaps.isEmpty, "\(gaps.count) menu bar rows with no palette row:\n\(gaps.joined(separator: "\n"))")
    }

    @Test func everySidebarProfileMenuRowHasAPaletteRow() {
        let services = Self.services()
        let palette = Self.paletteIDs(services.registry)
        var gaps: [String] = []
        for signedIn in [true, false] {
            let menu = ProfileMenuColumnTests.profileMenu(signedIn: signedIn, services: services)
            gaps += Self.gaps(in: [("profile menu", menu)], registry: services.registry, palette: palette)
        }
        #expect(gaps.isEmpty, "\(gaps.count) profile menu rows with no palette row:\n\(gaps.joined(separator: "\n"))")
    }

    /// Every action a right-click menu places (the catalog's menus, generated from placements).
    @Test func everyContextMenuActionHasAPaletteRow() {
        let services = Self.services()
        let registry = services.registry
        let palette = Self.paletteIDs(registry)
        var gaps: [String] = []
        for context in ActionMenuContext.allCases {
            let ids = ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: context))
            for id in ids {
                if let gap = Self.gap(id, registry: registry, palette: palette) { gaps.append("\(context): \(gap)") }
            }
        }
        #expect(gaps.isEmpty, "\(gaps.count) right-click rows with no palette row:\n\(gaps.joined(separator: "\n"))")
    }

    static let profiles = [
        BrowserProfileRecord(id: BrowserProfileRecord.defaultID, name: "Default"),
        BrowserProfileRecord(id: "work", name: "Work", icon: "💼", position: 1),
    ]

    /// The toolbar's profile menu for tab `tab-1`, whose profile is `current`.
    static func toolbarProfileMenu(
        _ services: AppServices,
        current: String = BrowserProfileRecord.defaultID,
        profiles list: [BrowserProfileRecord] = profiles,
        profileActions: Bool = true,
        header: (title: String, subtitle: String?, image: NSImage?)? = nil,
        usageScores: [String: Double] = [:],
        profileSwitchAction: ActionID = "browserProfile.moveTab"
    ) -> NSMenu {
        services.registry.makeBrowserProfileMenu(
            tabKey: "tab-1",
            current: current,
            profiles: list.map { ($0.id, $0.name) },
            profileActions: profileActions,
            header: header,
            images: BrowserProfileBadge.menuImages(list),
            profileSwitchAction: profileSwitchAction,
            usageScores: usageScores
        )
    }

    /// The simplified Chrome/Firefox-style toolbar profile menu on glass: current profile header first (non-interactive),
    /// quick-switch profiles (at most 5), then Add Profile…, New Incognito Window, and Manage Profiles….
    @Test func browserToolbarProfileMenuIsCompactAndLeadsWithCurrentProfile() throws {
        let services = Self.services()
        let registry = services.registry
        registry.context = registry.descriptors.reduce(into: ActionContext()) { $0.formUnion($1.requires) }
        let menu = Self.toolbarProfileMenu(
            services,
            current: "work",
            header: BrowserProfileBadge(monogram: "W", color: nil, name: "Work").menuHeader(.workspace)
        )
        let palette = Self.paletteIDs(registry)
        let gaps = Self.gaps(in: [("toolbar profile menu with a header", menu)], registry: registry, palette: palette)
        #expect(gaps.isEmpty, "\(gaps)")

        let header = try #require(menu.items.first)
        #expect(header.identifier == ActionRegistry.browserProfileHeaderID && header.title == "Work")
        if #available(macOS 14.4, *) { #expect(header.subtitle == BrowserProfileStrings.reason(.workspace)) }
        #expect(header.image != nil && header.view == nil)
        #expect(!header.isEnabled && ActionRegistry.menuRun(of: header) == nil)
        #expect(menu.items.filter { $0.state == .on }.isEmpty, "the header names the tab's profile: no checked row repeats it")

        let runs = menu.items.compactMap { item in ActionRegistry.menuRun(of: item).map { (item, $0) } }
        let move = try #require(runs.first { $0.1.id == "browserProfile.moveTab" })
        #expect(move.1.arguments["browserProfile"]?.stringValue == BrowserProfileRecord.defaultID)
        #expect(move.0.image != nil && !move.0.isAlternate)
        #expect(!menu.items.contains { $0.isAlternate }, "GlassMenu profile menu emits no hidden Option-alternate rows")
        #expect(!menu.items.contains { $0.identifier == ActionRegistry.browserProfileOtherProfilesID }, "no Other Profiles submenu when all profiles fit")

        let ids = runs.map(\.1.id)
        #expect(ids == ["browserProfile.moveTab", "browserProfile.new", "newIncognitoWindow", "openSettings"],
                "expected compact profile menu rows, got \(ids)")
        let manage = try #require(runs.last)
        #expect(manage.1.id == "openSettings" && manage.0 === menu.items.last)
        #expect(manage.1.arguments["section"] == nil && manage.1.arguments["setting"]?.stringValue == "card.browserProfiles")
        #expect(SettingsDeepLink.route(section: .rooms, setting: "card.browserProfiles") == "#/settings/browserProfiles?focus=card.browserProfiles")
        #expect(SettingsDeepLink.route(section: nil, setting: "card.browserProfiles") == "#/settings/browserProfiles?focus=card.browserProfiles")
        #expect(SettingsDeepLink.route(section: .browser, setting: "browserProfiles") == "#/settings/browserProfiles?focus=card.browserProfiles")
        // No separator first, last or doubled.
        let separators = menu.items.map(\.isSeparatorItem)
        #expect(separators.first == false && separators.last == false)
        #expect(!zip(separators, separators.dropFirst()).contains { $0 && $1 }, "two separators in a row")
    }

    /// Many profiles plus internal/test profiles: caps top-level switcher at 5 ranked by usage score, hides internal/lab/test
    /// profiles from the top list, and tucks both overflow and internal profiles into the Other Profiles submenu.
    @Test func browserToolbarProfileMenuCapsAtFiveRanksByUsageAndHidesInternalProfiles() throws {
        let services = Self.services()
        let registry = services.registry
        registry.context = registry.descriptors.reduce(into: ActionContext()) { $0.formUnion($1.requires) }
        let many: [BrowserProfileRecord] = [
            BrowserProfileRecord(id: BrowserProfileRecord.defaultID, name: "Default", position: 0),
            BrowserProfileRecord(id: "chief", name: "Chief", icon: "🤖", position: 1),
            BrowserProfileRecord(id: "personal", name: "Personal", icon: "👤", position: 2),
            BrowserProfileRecord(id: ActionRegistry.agentBrowserProfileID, name: "Agents", position: 3),
            BrowserProfileRecord(id: "work", name: "Work", icon: "🔑", position: 4),
            BrowserProfileRecord(id: "staging", name: "Staging", icon: "👤", position: 5),
            BrowserProfileRecord(id: "design", name: "Design", position: 6),
            BrowserProfileRecord(id: "lab-1", name: "slack-lab-1", icon: "🧪", position: 7),
            BrowserProfileRecord(id: "lab-2", name: "lab-fixture", icon: "🧪", position: 8),
            BrowserProfileRecord(id: "p6", name: "Profile 6", position: 9),
            BrowserProfileRecord(id: "probe", name: "e2e_probe", position: 10),
        ]
        // Profile 6 has the highest usage score, so it should rank first among the 5 top-level profiles.
        let menu = Self.toolbarProfileMenu(
            services,
            current: BrowserProfileRecord.defaultID,
            profiles: many,
            header: BrowserProfileBadge(monogram: "D", color: nil, name: "Default").menuHeader(.builtIn),
            usageScores: ["p6": 10.0, "staging": 5.0]
        )

        let topMoves = menu.items.compactMap { item -> (String, String)? in
            guard let run = ActionRegistry.menuRun(of: item), run.id == "browserProfile.moveTab",
                  let id = run.arguments["browserProfile"]?.stringValue else { return nil }
            return (id, item.title)
        }
        #expect(topMoves.count == ActionRegistry.maxQuickBrowserProfiles)
        #expect(topMoves.map(\.0) == ["p6", "staging", "chief", "personal", "work"])
        #expect(topMoves.map(\.1) == ["Profile 6", "Staging", "Chief", "Personal", "Work"],
                "titles stay clean without prepended emoji prefixes")

        let other = try #require(menu.items.first { $0.identifier == ActionRegistry.browserProfileOtherProfilesID })
        let submenu = try #require(other.submenu)
        let subMoves = submenu.items.compactMap { item -> String? in
            guard let run = ActionRegistry.menuRun(of: item), run.id == "browserProfile.moveTab" else { return nil }
            return run.arguments["browserProfile"]?.stringValue
        }
        #expect(subMoves == ["design", ActionRegistry.agentBrowserProfileID, "lab-1", "lab-2", "probe"],
                "overflow user profiles come first, then internal/lab/probe profiles")
        #expect(submenu.items.contains { $0.isSeparatorItem }, "overflow and internal profiles are separated")

        let palette = Self.paletteIDs(registry)
        let gaps = Self.gaps(in: [("many-profile menu", menu)], registry: registry, palette: palette)
        #expect(gaps.isEmpty, "\(gaps)")
    }

    @Test func everyBrowserToolbarProfileMenuRowHasAPaletteRow() {
        let services = Self.services()
        let palette = Self.paletteIDs(services.registry)
        let header = BrowserProfileBadge(monogram: "D", color: nil, name: "Default").menuHeader(.builtIn)
        let gaps = Self.gaps(
            in: [
                ("toolbar profile menu", Self.toolbarProfileMenu(services, header: header)),
                ("incognito toolbar profile menu", Self.toolbarProfileMenu(services, current: "", profileActions: false, profileSwitchAction: "browserProfile.newWindow")),
            ],
            registry: services.registry,
            palette: palette
        )
        #expect(gaps.isEmpty, "\(gaps.count) toolbar profile menu rows with no palette row:\n\(gaps.joined(separator: "\n"))")
    }

    /// `BrowserToolbarHandlers.profileMenu` uses no custom `item.view` (so `GlassMenu` renders every row on its glass),
    /// omits legacy bloated actions, and preserves clean titles without emoji prefixes.
    @Test func browserToolbarProfileMenuIsGlassReadyAndOmitsBloat() throws {
        let services = Self.services()
        let menu = BrowserToolbarHandlers.profileMenu(forTab: "tab-1", services: services)
        #expect(!menu.items.contains { $0.view != nil }, "GlassMenu skips items with custom views")
        let ids = Self.rows(menu, "").compactMap { ActionRegistry.menuRun(of: $0.1)?.id }
        #expect(ids.contains("browserProfile.new") && ids.contains("newIncognitoWindow") && ids.contains("openSettings"))
        #expect(!ids.contains("importFromBrowser") && !ids.contains("browser.extensions.webStore")
            && !ids.contains("browserProfile.rename") && !ids.contains("browserProfile.delete"),
                "legacy management/import rows stay in Settings > Browser Profiles and Command Palette")
    }

    /// An incognito tab's profile menu opens another profile in a new window rather than moving the incognito tab into a
    /// persistent profile, and still offers Default as a switch target.
    @Test func incognitoToolbarProfileMenuOpensProfilesInNewWindow() {
        let services = Self.services()
        let registry = services.registry
        registry.context = registry.descriptors.reduce(into: ActionContext()) { $0.formUnion($1.requires) }
        let menu = Self.toolbarProfileMenu(
            services,
            current: "",
            profileActions: false,
            header: BrowserProfileBadge.incognito(name: "Incognito").menuHeader(.builtIn),
            profileSwitchAction: "browserProfile.newWindow"
        )
        let runs = Self.rows(menu, "").compactMap { ActionRegistry.menuRun(of: $0.1) }
        #expect(runs.allSatisfy { $0.target?.kind != .browserProfile }, "\(runs.map(\.id))")
        let switched = runs.filter { $0.id == "browserProfile.newWindow" }.compactMap { $0.arguments["browserProfile"]?.stringValue }
        #expect(switched == [BrowserProfileRecord.defaultID, "work"])
        #expect(!runs.contains { $0.id == "browserProfile.moveTab" })
    }

    /// Every clickable row in the Helium-style Browser More (⋮) menu and its submenus maps to a
    /// registered palette action or whitelisted native Edit selector.
    @Test func everyBrowserMoreMenuRowHasAPaletteRow() {
        let services = Self.services()
        let registry = services.registry
        registry.context = registry.descriptors.reduce(into: ActionContext()) { $0.formUnion($1.requires) }
        let palette = Self.paletteIDs(registry)
        let buttons = BrowserToolbarButtonsView()
        let more = registry.makeBrowserMoreMenu(
            tabKey: "tab-1",
            buttons: [.choices("browserTheme"), .action("browser.media.show")],
            chromium: true,
            toolsFooter: []
        ) { buttons.zoomRow($0) }
        let gaps = Self.gaps(in: [("browser more menu", more)], registry: registry, palette: palette)
        #expect(gaps.isEmpty, "\(gaps.count) browser more menu rows with no palette row:\n\(gaps.joined(separator: "\n"))")
    }
}
