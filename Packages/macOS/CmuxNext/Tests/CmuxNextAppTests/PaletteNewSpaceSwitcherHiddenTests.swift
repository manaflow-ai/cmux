import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextPalette
@testable import CmuxNextSidebar
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Lawrence 2026-12-01: "we got rid of spaces, but we need to still keep it in cmd shift p; it should only be hidden by
/// default in the bottom center of the sidebar. but user should still be able to make spaces via cmd shift p". With the
/// switcher hidden (cmux.json without `sidebar.showSpaces`), New Space from the palette makes a space on the real
/// daemon and shows it, and Switch to Space reaches it again. cmux#48486 had turned every space action off with the
/// switcher, so the palette listed none and New Space was refused.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct PaletteNewSpaceSwitcherHiddenTests {
    @Test(arguments: [false, true])
    func newSpaceMakesAndShowsASpaceWhileTheSwitcherIsHidden(viaFooter: Bool) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-palette-space-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appending(path: "cmux.json")
            try Data("{}".utf8).write(to: file)
            let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(),
                                              fileURL: file, managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            services.settings = settings
            await settings.reload()
            #expect(!services.windows.spacesShown, "the switcher is hidden by default")

            let window = try #require(services.windows.active)
            let local = services.machines.local, registry = services.registry
            try await PasswordManagerRouteTests.until({ local.store.personal.isLoaded && local.supports(DaemonCapability.profiles.rawValue) },
                                                      report: { "personal state not loaded or no profiles-v1" })
            let first = window.state.profileID
            let before = Set(local.store.profileIDs)

            let listed = Set(RegistryPaletteProvider(registry: registry).makeItems().compactMap(\.actionID))
            #expect(listed.contains("space.new"), "the palette has no New Space while the switcher is hidden")
            #expect(listed.contains("space.switch"), "the palette has no Switch to Space while the switcher is hidden")
            if viaFooter {
                try #require(before.count == 1)
                let design = window.sidebar.container.sidebarView.design
                let saved = design.sidebarSections
                defer { design.sidebarSections = saved }
                design.sidebarSections.plus = .compact
                let menu = try #require(window.sidebar.container.sidebarView.createMenuProvider?())
                let index = try #require(menu.items.firstIndex { ActionRegistry.menuRun(of: $0)?.id == "space.new" })
                let item = menu.items[index]
                let validator = try #require(item.target as? any NSMenuItemValidation)
                try #require(validator.validateMenuItem(item))
                try #require(!item.isHidden)
                menu.performActionForItem(at: index)
            } else {
                #expect(registry.perform("space.new", invocation: ActionInvocation(origin: .user)), "New Space was refused")
            }
            try await PasswordManagerRouteTests.until({ !before.contains(window.state.profileID) && local.store.profile(window.state.profileID) != nil },
                                                      within: .seconds(30),
                                                      report: { "window on \(window.state.profileID.rawValue), spaces \(local.store.profileIDs.map(\.rawValue))" })
            #expect(local.store.profileIDs.count == before.count + 1)
            #expect(!services.windows.spacesShown)
            let made = window.state.profileID
            #expect(Set(local.store.profileIDs).subtracting(before) == [made], "New Space made \(Set(local.store.profileIDs).subtracting(before))")

            // The new space stays reachable from the palette: back to the first one, then to it again.
            let here = ActionTargetRef(kind: .window, id: window.state.id)
            #expect(registry.perform("space.switch", invocation: ActionInvocation(target: here, arguments: ["space": .string(first.rawValue)])))
            #expect(window.state.profileID == first, "Switch to Space left the window on \(window.state.profileID.rawValue)")
            #expect(registry.perform("space.switch", invocation: ActionInvocation(target: here, arguments: ["space": .string(made.rawValue)])))
            #expect(window.state.profileID == made, "Switch to Space did not reach the new space")
        }
    }
}
