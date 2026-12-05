import AppKit
@testable import CmuxNextApp
import CmuxNextActions
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// The sidebar's bottom band hides the macOS way (Leo, cx-wab7m): right-click a piece for
/// "Hide <piece>", right-click the band where it was for "Show <piece>". No trip to Settings.
/// Each piece is a cmux.json setting (`sidebar.showSpaces`, `sidebar.showProfileControl`), so a
/// hidden piece stays hidden after a relaunch, and Settings shows the same switch.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarBandHideTests {
    struct Harness {
        let services: AppServices
        let model: SidebarModel
        let sidebar: SidebarView
        let window: NSWindow
        let url: URL

        /// `sidebar.<key>` as cmux.json holds it now.
        func saved(_ key: String) -> Bool? {
            guard let data = try? Data(contentsOf: url), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return (root["sidebar"] as? [String: Any])?[key] as? Bool
        }

        /// Whether cmux.json is there and parses as an object, so a missing or unreadable file never passes for "the key is absent".
        func fileParses() -> Bool {
            guard let data = try? Data(contentsOf: url), let root = try? JSONSerialization.jsonObject(with: data) else { return false }
            return root is [String: Any]
        }
        var account: LayoutItemID { LayoutItemID("itm_account") }
        var showsProfileControl: Bool { sidebar.footerRegion.itemView(account) != nil }

        func tearDown() {
            window.close()
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }

        /// The menu a right-click at `point` (the sidebar's coordinates) opens: the hit view's,
        /// else its superviews' in turn, as AppKit passes an unhandled right-click up.
        func rightClick(at point: NSPoint) -> NSMenu? {
            sidebar.layoutSubtreeIfNeeded()
            let location = sidebar.convert(point, to: nil)
            guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                  let superview = sidebar.superview else { return nil }
            var view = sidebar.hitTest(superview.convert(point, from: sidebar))
            while let current = view {
                if let menu = current.menu(for: event) { return menu }
                view = current === sidebar ? nil : current.superview
            }
            return nil
        }

        /// A right-click in the band's empty space, at the sidebar's bottom-right.
        func rightClickBand() -> [String] {
            titles(rightClick(at: NSPoint(x: sidebar.bounds.maxX - 8, y: sidebar.bounds.maxY - 6)))
        }

        /// Waits for `condition` up to a deadline: the settings write and reload run on other
        /// tasks, which a fixed count of yields outran on a busy runner. The deadline only bounds a
        /// failure: in the full parallel run other suites hold the main thread for seconds at a time,
        /// and 10 s ended before the hide reached the sidebar (it landed later in the same test).
        func until(_ condition: () -> Bool, within timeout: Duration = .seconds(60)) async {
            let deadline = ContinuousClock.now + timeout
            while !condition(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
                sidebar.needsLayout = true
                sidebar.layoutSubtreeIfNeeded()
            }
        }
    }

    /// The local daemon reports `count` spaces: the band offers Show Spaces only from the second (no menu shows
    /// spaces before the person makes one in the command palette, Lawrence 2026-12-03).
    static func mirror(spaces count: Int, into services: AppServices) throws {
        let store = services.machines.local.store
        let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["profiles-v1","personal-mixed-order-v1"]}"#
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        var tree = DaemonTree(registryID: "s-local", workspaces: [])
        tree.personal = PersonalState(sessions: [SessionRecord(id: "s-local")],
                                      profiles: (0..<count).map { ProfileSnapshot(id: ProfileID(rawValue: "space\($0)"), name: "Space \($0)", index: $0) },
                                      pins: [], workspaces: [])
        store.apply(snapshot: tree)
    }

    func make(_ json: String = "{}", spaces: Int = 2) async throws -> Harness {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-band-hide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(json.utf8).write(to: url)
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        try Self.mirror(spaces: spaces, into: services)
        // The sidebar draws from the settings controller's design settings, as in the app (its own
        // instance here: suites run in parallel, and another sidebar reads the shared one).
        let design = DesignSettings()
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: design, fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        services.settings = settings
        await settings.reload()

        let model = SidebarModel()
        model.profiles = (0..<2).map { SidebarProfile(id: ProfileKey("space\($0)"), name: "Space \($0)") }
        let sidebar = SidebarView(model: model, design: design)
        sidebar.contextMenuProvider = { target in
            SidebarContextMenus.menu(for: target, model: model, services: services, scope: ThemeScope(level: .room))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false // ARC owns it; close() would release it once more
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        let harness = Harness(services: services, model: model, sidebar: sidebar, window: window, url: url)
        // Let the first layout and the settings load settle.
        await harness.until({ false }, within: .milliseconds(200))
        return harness
    }

    /// Every row title in `menu`, its submenus' too.
    static func titles(_ menu: NSMenu?) -> [String] {
        (menu?.items ?? []).flatMap { [$0.title] + titles($0.submenu) }.filter { !$0.isEmpty }
    }

    /// Spaces is off by default (https://github.com/manaflow-ai/cmux/issues/48355): a cmux.json without the key
    /// draws no dots and no "+", and the band offers Show Spaces. Showing writes the key; a dot's Hide Spaces
    /// takes it back out, since hidden is the default.
    @Test func spacesStartHiddenTheBandShowsThemAndADotHidesThemAgain() async throws {
        let h = try await make()
        defer { h.tearDown() }
        #expect(h.sidebar.profileBar.isHidden, "Spaces is off by default: no dots and no + in the footer")
        #expect(h.rightClickBand().contains("Show Spaces"))

        _ = h.services.registry.perform("sidebar.spaces.show")
        await h.until { !h.sidebar.profileBar.isHidden && h.saved("showSpaces") == true }
        #expect(!h.sidebar.profileBar.isHidden)
        #expect(h.saved("showSpaces") == true)
        #expect(!h.rightClickBand().contains("Show Spaces"))

        // Right-click a dot: its menu offers Hide Spaces.
        let dotMenu = SidebarContextMenus.menu(for: .profile(ProfileKey("space0")), model: h.model, services: h.services,
                                               scope: ThemeScope(level: .room))
        #expect(Self.titles(dotMenu).contains("Hide Spaces"))
        _ = h.services.registry.perform("sidebar.spaces.hide", invocation: ActionInvocation(target: ActionTargetRef(kind: .profile, id: "space0")))
        // Hidden is the default: the write removes the key (#38119), so cmux.json keeps no copy.
        await h.until { h.sidebar.profileBar.isHidden && h.fileParses() && h.saved("showSpaces") == nil }
        #expect(h.sidebar.profileBar.isHidden)
        #expect(h.fileParses(), "cmux.json is missing or does not parse")
        #expect(h.saved("showSpaces") == nil, "hidden is the default: sidebar.showSpaces leaves cmux.json")
        #expect(!h.rightClickBand().contains("Show Profile Button"))
    }

    /// One space (every new person): the band's menu has no Show Spaces. The command palette is the only way in.
    @Test func oneSpaceOffersNoShowSpacesInTheBand() async throws {
        let h = try await make(spaces: 1)
        defer { h.tearDown() }
        #expect(h.sidebar.profileBar.isHidden)
        #expect(!h.rightClickBand().contains("Show Spaces"), "the band advertises spaces with one space")
    }

    @Test func theProfileButtonHidesFromItsMenuAndTheBandShowsItAgain() async throws {
        let h = try await make(#"{"sidebar":{"showSpaces":true}}"#)
        defer { h.tearDown() }
        #expect(h.showsProfileControl)
        let itemMenu = h.services.registry.makeContextMenu(for: .sidebarItem, target: ActionTargetRef(kind: .sidebarItem, id: h.account.rawValue))
        #expect(Self.titles(itemMenu).contains("Hide Profile Button"))
        // Another item's menu has no Hide Profile Button.
        let other = h.services.registry.makeContextMenu(for: .sidebarItem, target: ActionTargetRef(kind: .sidebarItem, id: "itm_settings"))
        #expect(!Self.titles(other).contains("Hide Profile Button"))

        _ = h.services.registry.perform("sidebar.profileControl.hide",
                                        invocation: ActionInvocation(target: ActionTargetRef(kind: .sidebarItem, id: h.account.rawValue)))
        await h.until { !h.showsProfileControl && h.saved("showProfileControl") == false }
        #expect(!h.showsProfileControl)

        let band = h.rightClickBand()
        #expect(band.contains("Show Profile Button"))
        #expect(!band.contains("Show Spaces"))
        _ = h.services.registry.perform("sidebar.profileControl.show")
        // Shown is the default: the write removes the key (#38119), so cmux.json keeps no copy.
        await h.until { h.showsProfileControl && h.fileParses() && h.saved("showProfileControl") == nil }
        #expect(h.showsProfileControl)
        #expect(h.fileParses(), "cmux.json is missing or does not parse")
        #expect(h.saved("showProfileControl") == nil, "shown is the default: sidebar.showProfileControl leaves cmux.json")
    }

    /// Relaunch: cmux.json still says hidden, so the band draws neither piece, and its empty
    /// space still offers both Show rows.
    @Test func hiddenPiecesStayHiddenAfterARelaunch() async throws {
        let h = try await make(#"{"sidebar":{"showSpaces":false,"showProfileControl":false}}"#)
        defer { h.tearDown() }
        #expect(h.sidebar.profileBar.isHidden)
        #expect(!h.showsProfileControl)
        let band = h.rightClickBand()
        #expect(band.contains("Show Spaces"))
        #expect(band.contains("Show Profile Button"))
    }
}
